import AppKit
import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
enum ManualCheckHarness {
    static func prohibitActivation() {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    static func jsonObject(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    static func makeSession(
        in directory: URL,
        preferences: UserDefaults,
        secrets: any SecretStore = MemorySecretStore(),
        huggingFace: HuggingFaceConnection? = nil
    ) -> StudioSession {
        StudioSession(
            preferences: preferences,
            huggingFace: huggingFace ?? HuggingFaceConnection(secrets: secrets),
            secrets: secrets,
            computeURL: directory.appendingPathComponent("compute.json")
        )
    }

    static func makeShotsStore(project: ProductionProject, sceneID: SceneID) throws -> ShotsStore {
        let url = project.shotsURL(for: sceneID)
        return try ShotsStore(catalog: .bundled(), document: ShotsDocumentFile.load(from: url).document, saveURL: url)
    }
}

@MainActor
@Suite("Manual state checks", .serialized)
struct ManualStateChecksTests {
    private static let nativeCanvas = ShotCanvas(width: 640, height: 1120)

    @Test func newSceneStartFieldsDistinguishNewFilmShapeFromExistingFilmCast() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("manual-scene-start")
        defer { try? FileManager.default.removeItem(at: root) }

        var newFilmStart = SceneStart()
        let newFilm = ShotControls(
            content: SceneStartFields(
                project: nil,
                casts: [:],
                start: Binding(get: { newFilmStart }, set: { newFilmStart = $0 })
            )
            .pickerStyle(.inline),
            size: CGSize(width: 600, height: 320)
        )
        defer { newFilm.close() }
        try await newFilm.requireText("Shape")
        try await newFilm.requireText("Style")
        try await newFilm.requireText("9:16")
        try await newFilm.requireText("16:9")
        #expect(!newFilm.containsText("Cast"))
        let portraitControl = try #require(newFilm.find("9:16", control: true))
        let portraitValue: Any? = portraitControl.accessibilityValue?()
        #expect(portraitValue as? Int == 1)
        try await newFilm.press("16:9")
        #expect(newFilmStart.shape == .landscape)

        var project = try ProductionProject.create(at: root)
        let nora = project.newAsset(name: "NORA7", role: .character)
        try project.storeAsset(nora)
        let rooftop = try project.createScene(
            named: "Rooftop scene",
            cast: [SceneCastMember(slug: nora.slug)]
        )
        var existingStart = SceneStart()
        let existing = ShotControls(
            content: SceneStartFields(
                project: project,
                casts: project.reusableCasts(),
                start: Binding(get: { existingStart }, set: { existingStart = $0 })
            )
            .pickerStyle(.inline),
            size: CGSize(width: 600, height: 360)
        )
        defer { existing.close() }
        try await existing.requireText("Cast")
        try await existing.requireText("Style")
        try await existing.requireText("Choose later")
        try await existing.requireText("Same as \(rooftop.name)")
        #expect(!existing.containsText("Shape"))
        try await existing.press("Same as \(rooftop.name)")
        #expect(existingStart.castFrom == rooftop.id)
    }

    @Test func shotSetupShowsServerlessQualityOnlyForRef2VAAndSpeedOnlyInAdvanced() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("manual-setup-controls")
        let preferences = IsolatedDefaults()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
        var project = try ProductionProject.create(at: root)
        let nora = project.newAsset(name: "NORA7", role: .character)
        try project.storeAsset(nora)
        _ = try writeTestRefPackBuild(
            in: root, slug: nora.slug, name: nora.name, role: .character, buildID: "v1", latentEdge: 32
        )
        let scene = try project.createScene(named: "Rooftop scene")
        let shot = scene.shots[0]
        let session = ManualCheckHarness.makeSession(in: root, preferences: preferences.defaults)
        session.production = project
        let store = try ManualCheckHarness.makeShotsStore(project: project, sceneID: scene.id)

        func renderSetup(plan: Binding<ShotPlan>, advanced: Bool) async throws -> ShotControls {
            session.advancedUser = advanced
            let requirements = project.shotRequirements(
                scene: scene, shot: shot, plan: plan.wrappedValue, edit: SceneEdit(),
                adapterFolder: { _ in throw CancellationError() }
            )
            let controls = ShotControls(
                content: ShotSetupStep(
                    session: session, project: project, store: store, scene: scene, shot: shot, takes: [],
                    plan: plan, savePlan: { plan.wrappedValue = $0 }, requirements: requirements,
                    changeFrame: { _, _ in }
                )
                .pickerStyle(.inline),
                size: CGSize(width: 1200, height: 860)
            )
            try await controls.requireText("Generation")
            return controls
        }

        // A shot without RefPacks has the same choice. Speed stays hidden with Advanced OFF.
        var fl2vaPlan = ShotPlan(writtenShot: "A quiet street in rain.")
        let fl2vaOff = try await renderSetup(
            plan: Binding(get: { fl2vaPlan }, set: { fl2vaPlan = $0 }), advanced: false
        )
        try await fl2vaOff.requireText("Serverless quality")
        #expect(!fl2vaOff.containsText("Speed"))
        fl2vaOff.close()

        // Ref2VA with Advanced OFF shows Serverless quality (Automatic / Maximum quality), keeps Speed hidden.
        var ref2vaPlan = ShotPlan(
            writtenShot: "NORA7 turns towards the skyline.",
            routes: [ShotRoute(slug: nora.slug, method: .refpack, buildID: "v1")]
        )
        let ref2vaOff = try await renderSetup(
            plan: Binding(get: { ref2vaPlan }, set: { ref2vaPlan = $0 }), advanced: false
        )
        try await ref2vaOff.requireText("Serverless quality")
        try await ref2vaOff.requireText("Automatic")
        try await ref2vaOff.requireText("Maximum quality")
        #expect(!ref2vaOff.containsText("Speed"))
        try await ref2vaOff.press("Maximum quality")
        #expect(ref2vaPlan.serverlessQuality == .maximum)
        ref2vaOff.close()

        // Ref2VA with Advanced ON reveals Speed alongside Serverless quality.
        let ref2vaOn = try await renderSetup(
            plan: Binding(get: { ref2vaPlan }, set: { ref2vaPlan = $0 }), advanced: true
        )
        try await ref2vaOn.requireText("Serverless quality")
        try await ref2vaOn.requireText("Speed")
        ref2vaOn.close()
    }

    @Test func serverlessRenderSheetConditionalsCoverSingleTakeSequenceAndReroll() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("manual-sequence-picker")
        let preferences = IsolatedDefaults()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let fixture = try await buildSequenceFixture(in: root, preferences: preferences.defaults)
        let first = try #require(fixture.sequence.first)
        #expect(fixture.sequence.map(\.shot.name) == ["Arrival", "Railing"])

        // Single eligible shot without a matching completed native take hides the Render picker.
        let single = makeRenderSheet(fixture: fixture, sequence: [first], priorTakes: [])
        try await single.requireText("Render one take")
        #expect(!single.containsText("This shot"))
        #expect(!single.containsText("Reroll last take with a new seed"))
        single.close()

        // Two contiguous eligible shots reveal This shot and Through Railing · 2 shots.
        let pair = makeRenderSheet(fixture: fixture, sequence: fixture.sequence, priorTakes: [])
        try await pair.requireText("This shot")
        try await pair.requireText("Through Railing · 2 shots")
        #expect(!pair.containsText("Reroll last take with a new seed"))
        try await pair.press("Through Railing · 2 shots")
        try await pair.requireText("Render 2 shots")
        try await pair.requireText("Arrival → Railing")
        pair.close()

        // Matching completed native last take reveals Reroll last take with a new seed.
        let reroll = makeRenderSheet(fixture: fixture, sequence: [first], priorTakes: [fixture.completedNativeTake])
        try await reroll.requireText("This shot")
        try await reroll.requireText("Reroll last take with a new seed")
        try await reroll.press("Reroll last take with a new seed")
        try await reroll.requireText("Reroll last take")
        reroll.close()
    }

    @Test func castAppearancesRevealsPickerAndRenameOnlyAfterSecondLook() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("manual-cast-appearances")
        let preferences = IsolatedDefaults()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
        var project = try ProductionProject.create(at: root)
        let nora = project.newAsset(name: "NORA7", role: .character)
        try project.storeAsset(nora)
        let session = ManualCheckHarness.makeSession(in: root, preferences: preferences.defaults)
        session.production = project

        let single = ShotControls(
            content: CastAppearances(session: session, asset: nora, project: project).pickerStyle(.inline),
            size: CGSize(width: 520, height: 180)
        )
        try await single.requireText("New appearance…")
        #expect(!single.containsText("Appearance"))
        #expect(!single.containsText("Name…"))
        single.close()

        let second = try project.addAppearance(named: "Short hair", copying: nora.id)
        session.production = project
        let multiple = ShotControls(
            content: CastAppearances(session: session, asset: second, project: project).pickerStyle(.inline),
            size: CGSize(width: 520, height: 180)
        )
        defer { multiple.close() }
        try await multiple.requireText("New appearance…")
        try await multiple.requireText("Appearance")
        try await multiple.requireText("Name…")
        try await multiple.requireText("Default")
        try await multiple.requireText("Short hair")
        try await multiple.press("Default")
        #expect(session.castSelection == nora.id)
    }

    @Test func wardrobeAssignsWornByOnOutfitInSceneCastAndWearsOnCharacterInShotRoute() async throws {
        ManualCheckHarness.prohibitActivation()
        let root = temporaryTestDirectory("manual-wardrobe")
        let preferences = IsolatedDefaults()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
        var project = try ProductionProject.create(at: root)
        let nora = project.newAsset(name: "NORA7", role: .character)
        let jacket = project.newAsset(name: "Leather jacket", role: .outfit)
        try project.storeAsset(nora)
        try project.storeAsset(jacket)
        let cast = [SceneCastMember(slug: nora.slug), SceneCastMember(slug: jacket.slug)]
        let scene = try project.createScene(named: "Rooftop scene", cast: cast)
        let session = ManualCheckHarness.makeSession(in: root, preferences: preferences.defaults)
        session.production = project
        let store = try ManualCheckHarness.makeShotsStore(project: project, sceneID: scene.id)

        let sceneCast = ShotControls(
            content: SceneCastSheet(session: session, project: project, store: store, scene: scene, start: cast)
                .pickerStyle(.inline),
            size: CGSize(width: 560, height: 520)
        )
        try await sceneCast.requireText("Worn by")
        try await sceneCast.requireText("Nobody")
        #expect(!sceneCast.containsText("Wears"))
        try await sceneCast.press("NORA7")
        try await sceneCast.press("Save cast")
        #expect(project.sceneCast(scene.id).first { $0.slug == jacket.slug }?.wornBy == nora.slug)
        sceneCast.close()

        var characterRoute = ShotRoute(slug: nora.slug, method: .refpack)
        var wornOutfit: String?
        let characterEditor = ShotControls(
            content: ShotRouteEditor(
                session: session, project: project,
                route: Binding(get: { characterRoute }, set: { characterRoute = $0 }),
                takeVariant: .ref2va, model: .h3, outfits: [jacket],
                wornOutfit: Binding(get: { wornOutfit }, set: { wornOutfit = $0 })
            )
            .pickerStyle(.inline),
            size: CGSize(width: 460, height: 480)
        )
        try await characterEditor.requireText("Wears")
        try await characterEditor.requireText("None")
        try await characterEditor.requireText("Leather jacket")
        #expect(!characterEditor.containsText("Worn by"))
        try await characterEditor.press("Leather jacket")
        #expect(wornOutfit == jacket.slug)
        characterEditor.close()

        var outfitRoute = ShotRoute(slug: jacket.slug, method: .refpack)
        let outfitEditor = ShotControls(
            content: ShotRouteEditor(
                session: session, project: project,
                route: Binding(get: { outfitRoute }, set: { outfitRoute = $0 }),
                takeVariant: .ref2va, model: .h3, outfits: [jacket],
                wornOutfit: .constant(nil)
            )
            .pickerStyle(.inline),
            size: CGSize(width: 460, height: 480)
        )
        try await outfitEditor.requireText("Method")
        #expect(!outfitEditor.containsText("Wears"))
        #expect(!outfitEditor.containsText("Worn by"))
        outfitEditor.close()
    }

    private struct SequenceFixture {
        let session: StudioSession
        let project: ProductionProject
        let plan: ShotPlan
        let sequence: [NativeH3Plan]
        let completedNativeTake: TakeRecord
    }

    private func buildSequenceFixture(in root: URL, preferences: UserDefaults) async throws -> SequenceFixture {
        let secrets = HuggingFaceTestSecrets(["huggingface": "publisher"])
        let session = ManualCheckHarness.makeSession(
            in: root, preferences: preferences, secrets: secrets,
            huggingFace: huggingFaceTestConnection(secrets, HuggingFaceAuthFixture())
        )
        session.gpu.provider = RunPodProvider(key: "rpa_fixture", transport: FilmAccountFixture())
        try secrets.save("read-only", account: session.gpu.renderTokenKey)
        await session.huggingFace.load()
        _ = try await session.huggingFace.loadPublishingProfile()

        var project = try ProductionProject.create(at: root)
        let nora = project.newAsset(name: "NORA7", role: .character)
        try project.storeAsset(nora)
        _ = try writeTestRefPackBuild(
            in: root, slug: nora.slug, name: nora.name, role: .character, buildID: "v1", latentEdge: 32
        )
        var scene = try project.createScene(named: "Rooftop scene")
        scene.shots[0].name = "Arrival"
        scene.shots[0].frameCount = 124
        scene.shots[0].canvas = Self.nativeCanvas
        var plan = ShotPlan(
            writtenShot: "NORA7 walks to the parapet.",
            routes: [ShotRoute(slug: nora.slug, method: .refpack, buildID: "v1")],
            requestedSeconds: 5
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.7)
        try project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)

        var beat2 = scene.shots[0]
        beat2.id = "beat-2"
        beat2.name = "Railing"
        var beat3 = scene.shots[0]
        beat3.id = "beat-3"
        beat3.name = "Blocked"
        scene.shots.append(contentsOf: [beat2, beat3])
        try project.savePlan(plan, sceneID: scene.id, shotID: beat2.id)
        var maxQuality = plan
        maxQuality.serverlessQuality = .maximum
        try project.savePlan(maxQuality, sceneID: scene.id, shotID: beat3.id)

        let sequence = NativeH3Plan.sequence(
            from: scene.shots[0], draft: plan, scene: scene, project: project, edit: SceneEdit(),
            adapterFolder: { _ in throw CancellationError() }
        )
        let first = try #require(sequence.first)
        var previous = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: first.shot.id, frames: 124
        )
        var prepared = try await project.freezeTake(
            scene: scene, shot: first.shot, plan: plan, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        try first.fit.prepare(&prepared)
        previous.request = prepared.request
        previous.setup = prepared.setup
        #expect(first.canReroll(previous))
        return SequenceFixture(
            session: session, project: project, plan: plan, sequence: sequence, completedNativeTake: previous
        )
    }

    private func makeRenderSheet(
        fixture: SequenceFixture,
        sequence: [NativeH3Plan],
        priorTakes: [TakeRecord]
    ) -> ShotControls {
        ShotControls(
            content: ServerlessRenderSheet(
                session: fixture.session, project: fixture.project, draft: fixture.plan, priorTakes: priorTakes,
                nativeShot: sequence.first?.fit, sequence: sequence, submitNative: { _, _ in },
                renderRepos: .constant(""), transport: FilmAccountFixture(),
                onCancel: {}, onSubmit: { _, _, _ in }
            )
            .pickerStyle(.inline),
            size: CGSize(width: 600, height: 820)
        )
    }
}
