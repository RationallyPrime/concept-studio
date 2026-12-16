import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
extension ShotOutfitAssignmentTests {
    @Test func castReferenceUsageTracksWearerChangesAndNeverGuessesFromAssetNames() throws {
        let root = temporaryTestDirectory("f64-cast-preview")
        defer { try? FileManager.default.removeItem(at: root) }
        var fixture = try makeCastReferenceUsageFixture(at: root)

        let initial = try #require(
            try fixture.project.h3ReferenceUsage(scene: fixture.scene, shot: fixture.shot, plan: fixture.plan)
        )
        #expect(initial.hasApprovedPrompt && initial.tagProblems.isEmpty)
        let byKey = Dictionary(uniqueKeysWithValues: initial.groups.map {
            ("\($0.group.slug):\($0.group.role.rawValue)", $0)
        })
        #expect(byKey["\(fixture.keeper.slug):character"]?.nativeLabels == ["<Subject 1>", "<Picture 1>"])
        #expect(byKey["\(fixture.keeper.slug):character"]?.status == .explicitAction)
        #expect(byKey["\(fixture.keeper.slug):audio"]?.nativeLabels == ["<Audio 1>"])
        #expect(byKey["\(fixture.keeper.slug):audio"]?.status == .automaticCompanion)
        #expect(byKey["\(fixture.guest.slug):character"]?.nativeLabels == ["<Subject 2>", "<Picture 2>"])
        #expect(byKey["\(fixture.guest.slug):character"]?.status == .unmentioned)
        #expect(byKey["\(fixture.coat.slug):outfit"]?.nativeLabels == ["<Picture 3>"])
        #expect(byKey["\(fixture.coat.slug):outfit"]?.status == .boundWardrobe)
        #expect(byKey["\(fixture.coat.slug):outfit"]?.wearer?.displayLabel == "Keeper (<Subject 1>)")
        #expect(byKey["\(fixture.coat.slug):outfit"]?.wearer?.addressedInAction == true)
        #expect(byKey["\(fixture.kitchen.slug):location"]?.nativeLabels == ["<Picture 4>"])
        #expect(byKey["\(fixture.kitchen.slug):location"]?.status == .unmentioned)
        #expect(byKey["\(fixture.walk.slug):video"]?.nativeLabels == ["<Video 1>"])
        #expect(byKey["\(fixture.walk.slug):video"]?.status == .explicitAction)
        #expect(initial.unaddressedGroups.map(\.group.slug) == [fixture.guest.slug, fixture.kitchen.slug])

        // Reassigning the outfit to Guest immediately updates the preview without rewriting prose.
        fixture.plan.assignOutfit(fixture.coat.slug, to: fixture.guest.slug, assets: fixture.project.assets)
        let moved = try #require(
            try fixture.project.h3ReferenceUsage(scene: fixture.scene, shot: fixture.shot, plan: fixture.plan)
        )
        let movedCoat = try #require(moved.groups.first { $0.group.slug == fixture.coat.slug })
        #expect(movedCoat.wearer?.displayLabel == "Guest (<Subject 2>)")
        #expect(movedCoat.wearer?.addressedInAction == false && movedCoat.isUnaddressed)
        #expect(fixture.plan.writtenShot == "<Subject 1> crosses the kitchen following <Video 1>.")
    }

    @Test func castReferenceUsageMatchesFrozenGroupsRetainsUnmentionedAssetsAndKeepsUnknownTagError() async throws {
        let root = temporaryTestDirectory("f64-cast-freeze")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeCastReferenceUsageFixture(at: root)
        let preview = try #require(
            try fixture.project.h3ReferenceUsage(scene: fixture.scene, shot: fixture.shot, plan: fixture.plan)
        )

        // Intentionally unmentioned assets never block freeze, disappear, or rewrite prose.
        let take = try await fixture.project.freezeTake(
            scene: fixture.scene, shot: fixture.shot, plan: fixture.plan, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(take.request.reviewedPrompt == "<Subject 1> crosses the kitchen following <Video 1>.")
        #expect(take.request.routes.map(\.slug) == fixture.plan.routes.map(\.slug))
        let window = try #require(take.request.refPackWindows?.first)
        #expect(Set(window.labels) == Set(preview.groups.flatMap(\.group.tags)))
        let refSections = try #require(take.request.controls["35.reference_sections"]?.stringValue)
        for label in preview.groups.flatMap(\.nativeLabels) {
            #expect(refSections.contains(label))
        }

        // Long take retains unmentioned room across every window, matching the preview's explanation.
        var longScene = fixture.scene
        longScene.shots[0].frameCount = ShotPlan.frameCount(seconds: 36)
        var longPlan = fixture.plan
        longPlan.requestedSeconds = 36
        let longPreview = try #require(
            try fixture.project.h3ReferenceUsage(scene: longScene, shot: longScene.shots[0], plan: longPlan)
        )
        let longKitchen = try #require(longPreview.groups.first { $0.group.slug == fixture.kitchen.slug })
        #expect(longKitchen.isUnaddressed)
        #expect(
            longKitchen.retentionConsequence
                .contains("if final beat prompts written at freeze do not scope it")
        )
        // When final beat prompts leave <Picture 4> unmentioned, every window retains it;
        // when final beat prompts scope <Subject 2> to window 1, window 3 omits <Subject 2>.
        let longTake = try await fixture.project.freezeTake(
            scene: longScene, shot: longScene.shots[0], plan: longPlan, catalog: .bundled(),
            writePrompts: { _ in [
                "<Subject 1> greets <Subject 2>.",
                "<Subject 1> turns alone.",
                "<Subject 1> exits.",
            ] },
            adapterFolder: { _ in throw CancellationError() }
        )
        let longWindows = try #require(longTake.request.refPackWindows)
        #expect(longWindows.count == 3)
        #expect(longWindows.allSatisfy { $0.labels.contains("<Picture 4>") })
        #expect(longWindows[0].labels.contains("<Picture 2>") && !longWindows[2].labels.contains("<Picture 2>"))

        // Setup's separate 35.soundscape and 35.music fields count as explicit sound participation.
        var soundFixture = try makeCastReferenceUsageFixture(at: root.appendingPathComponent("sound-field"))
        soundFixture.plan.controls[H3CockpitFieldAddress(node: "35", input: "soundscape").fieldID] =
            .string("Echoing voice from <Audio 1> fills the corridor.")
        let soundPreview = try #require(
            try soundFixture.project.h3ReferenceUsage(
                scene: soundFixture.scene, shot: soundFixture.shot, plan: soundFixture.plan
            )
        )
        let soundAudio = try #require(soundPreview.groups.first { $0.group.role == .audio })
        #expect(soundAudio.status == .explicitAction && soundAudio.matchedActionTags == ["<Audio 1>"])

        // Nonexistent label keeps the existing error in both preview and freeze.
        var badPlan = fixture.plan
        badPlan.writtenShot = "<Subject 1> looks at <Picture 99>."
        let badPreview = try #require(
            try fixture.project.h3ReferenceUsage(scene: fixture.scene, shot: fixture.shot, plan: badPlan)
        )
        #expect(badPreview.tagProblems.contains { $0.contains("<Picture 99>") })
        await #expect(throws: StudioError.self) {
            _ = try await fixture.project.freezeTake(
                scene: fixture.scene, shot: fixture.shot, plan: badPlan, catalog: .bundled(),
                adapterFolder: { _ in throw CancellationError() }
            )
        }
    }
}

private struct CastReferenceUsageFixture {
    var project: ProductionProject
    var scene: PrevisScene
    var shot: Shot
    var plan: ShotPlan
    let keeper: ProductionAsset
    let guest: ProductionAsset
    let coat: ProductionAsset
    let kitchen: ProductionAsset
    let walk: ProductionAsset
}

private func makeCastReferenceUsageFixture(at root: URL) throws -> CastReferenceUsageFixture {
    var project = try ProductionProject.create(at: root)
    let scene = try project.createScene(named: "Crossing")
    let shot = scene.shots[0]
    let keeper = project.newAsset(name: "Keeper", role: .character)
    let guest = project.newAsset(name: "Guest", role: .character)
    let coat = project.newAsset(name: "Wool Coat", role: .outfit)
    let kitchen = project.newAsset(name: "Kitchen", role: .location)
    let walk = project.newAsset(name: "Walk Clip", role: .video)
    for asset in [keeper, guest, coat, kitchen, walk] {
        try project.storeAsset(asset)
    }
    _ = try writeTestRefPackBuild(
        in: root, slug: keeper.slug, name: keeper.name, role: .character,
        buildID: "v1", includeAudio: true, seedByte: 1, latentEdge: 32
    )
    _ = try writeTestRefPackBuild(
        in: root, slug: guest.slug, name: guest.name, role: .character,
        buildID: "v1", seedByte: 2, latentEdge: 32
    )
    _ = try writeTestRefPackBuild(
        in: root, slug: coat.slug, name: coat.name, role: .outfit,
        buildID: "v1", seedByte: 3, latentEdge: 32
    )
    _ = try writeTestRefPackBuild(
        in: root, slug: kitchen.slug, name: kitchen.name, role: .location,
        buildID: "v1", seedByte: 4, latentEdge: 32
    )
    _ = try writeTestVideoRefPackBuild(
        in: root, slug: walk.slug, name: walk.name, role: .video, buildID: "v1", seedByte: 5, latentEdge: 32
    )
    var plan = ShotPlan(
        writtenShot: "<Subject 1> crosses the kitchen following <Video 1>.",
        routes: [
            ShotRoute(slug: keeper.slug, method: .refpack, buildID: "v1"),
            ShotRoute(slug: guest.slug, method: .refpack, buildID: "v1"),
            ShotRoute(slug: coat.slug, method: .refpack, buildID: "v1"),
            ShotRoute(slug: kitchen.slug, method: .refpack, buildID: "v1"),
            ShotRoute(slug: walk.slug, method: .refpack, buildID: "v1"),
        ]
    )
    plan.branches.insert(.manualPrompts)
    plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
    plan.assignOutfit(coat.slug, to: keeper.slug, assets: project.assets)
    return CastReferenceUsageFixture(
        project: project, scene: scene, shot: shot, plan: plan,
        keeper: keeper, guest: guest, coat: coat, kitchen: kitchen, walk: walk
    )
}

private func writeTestVideoRefPackBuild(
    in projectDirectory: URL,
    slug: String,
    name: String,
    role: ReferenceAssetRole,
    buildID: String,
    seedByte: UInt8,
    latentEdge: Int
) throws -> ReferenceAssetRecord {
    let buildDir = ReferenceAssetCatalog.folder(inProject: projectDirectory)
        .appendingPathComponent(slug, isDirectory: true)
        .appendingPathComponent(buildID, isDirectory: true)
    let refpackDir = buildDir.appendingPathComponent("refpack", isDirectory: true)
    try FileManager.default.createDirectory(at: refpackDir, withIntermediateDirectories: true)

    let latentKey = "references.0.latent"
    let visionKey = "references.0.vision"
    let tensors: [String: SafetensorsTensor] = [
        latentKey: SafetensorsTensor(
            dtype: "F32", shape: [1, 24, 2, latentEdge, latentEdge],
            data: Data(repeating: seedByte, count: 24 * 2 * latentEdge * latentEdge * 4)
        ),
        visionKey: SafetensorsTensor(
            dtype: "F32", shape: [1, 2, 2, 3], data: Data(repeating: seedByte, count: 12 * 4)
        ),
    ]
    let manifest: JSONValue = .object([
        "format": .string("bexplains.refpack"), "version": .int(1),
        "name": .string(slug), "target": .string("h3"), "source_target": .string("h3_video"),
        "encoder_class": .string("minimax_h3.MiniMaxH3VideoVAE"),
        "entries": .array([.object([
            "kind": .string("video"), "latent_key": .string(latentKey), "vision_key": .string(visionKey),
        ])]),
    ])
    let packURL = refpackDir.appendingPathComponent("\(slug).safetensors")
    try SafetensorsFile(
        metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()],
        tensors: tensors
    ).write(to: packURL)
    let sizeBytes = try Data(contentsOf: packURL).count
    let digest = try RunArtifacts.sha256(of: packURL)
    let artifact = ShotsMedia.ReferenceAssetArtifact(
        kind: .refpackVisual,
        path: "refpack/\(slug).safetensors",
        entryCount: 1,
        entryKinds: [.video],
        tokens: 512,
        sizeBytes: sizeBytes,
        sha256: digest
    )
    let receipt = ShotsMedia.ReferenceAssetReceipt(
        slug: slug,
        name: name,
        role: role,
        description: "",
        visualTokensRefPack: 512,
        audioTokens: 0,
        artifacts: [artifact],
        createdAt: "2026-12-10T12:00:00Z"
    )
    try JSONEncoder().encode(receipt).write(to: buildDir.appendingPathComponent("receipt.json"))
    return ReferenceAssetRecord(receipt: receipt, buildDirectory: buildDir)
}
