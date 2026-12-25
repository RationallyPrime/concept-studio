import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
struct NativeH3ShotTests {
    let canvas = ShotCanvas(width: 640, height: 1120)

    @Test func nativeVisionRowsMatchTheEncoderGrid() {
        let rows = ReferenceAssetSafetensors.imageVisionRows(forVisionShape:)
        #expect(rows([1, 640, 1120, 3]) == 700)
        #expect(rows([1, 2048, 2048, 3]) == 4096)
        #expect(rows([1, 80, 112, 3]) == 8) // Half a grid unit rounds to even on both axes.
        #expect(rows([1, 32, 32, 3]) == 4)
        #expect(rows([1, 4096, 4096, 3]) == 12544)
        #expect(rows([1, 0, 32, 3]) == nil)
        #expect(rows([2, 64, 64, 3]) == nil)
    }

    @Test func nativePreviewCountsVisionSeparatelyFromLatentsAfterDeduplication() throws {
        let dir = temporaryTestDirectory("refasset-vision-rows")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = SceneBundleEntryInput(fileURL: dir.appendingPathComponent("still.safetensors"), role: .subject)
        let frame = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 96, 128, 3])
        try writeRefPackFixture(to: input.fileURL, name: "still", target: "h3", entries: [frame, frame])
        let map = try ReferenceAssetSafetensors.previewSceneMap(entries: [input, input], bundleName: "shot")
        #expect(map.deduplicatedCount == 1)
        #expect(map.totalTokens == 8)
        #expect(map.imageVisionRows == 24)
        let restored = try JSONDecoder().decode(SceneReferenceMap.self, from: JSONEncoder().encode(map))
        #expect(restored.imageVisionRows == nil)
        #expect(restored.totalTokens == map.totalTokens)
    }

    @Test func capacityUsesTheCompiledBudget() {
        func fit(_ frames: Int, _ pictures: Int, _ tokens: Int) -> NativeH3Shot? {
            NativeH3Shot(
                canvas: canvas,
                frames: frames,
                pictures: pictures,
                referenceTokens: tokens,
                visionRows: tokens
            )
        }
        #expect(fit(124, 6, 4200)?.attentionGroups == 1)
        #expect(fit(243, 6, 4200)?.attentionGroups == 1)
        #expect(fit(362, 0, 0)?.attentionGroups == 1)
        #expect(fit(362, 2, 1400)?.attentionGroups == 8)
        #expect(fit(362, 6, 4200)?.attentionGroups == 8)
        #expect(fit(362, 2, 4201) == nil)
        #expect(fit(243, 7, 4200) == nil)
        #expect(fit(124, 2, 0) == nil)
        #expect(NativeH3Shot(canvas: canvas, frames: 124, pictures: 1, referenceTokens: 700, visionRows: 4201) == nil)
        #expect(fit(121, 2, 1400) == nil)
        #expect(fit(379, 2, 1400) == nil)
        #expect(NativeH3Shot(
            canvas: .init(width: 1920, height: 1088),
            frames: 124, pictures: 6, referenceTokens: 4200, visionRows: 4200
        ) == nil)
    }

    @Test func frozenShotHonorsTheQualitySelectionAndKeepsItsWorker() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Harbor")
        scene.shots[0].frameCount = 124
        scene.shots[0].canvas = canvas
        let shot = scene.shots[0]
        let asset = project.newAsset(name: "Boat", role: .character)
        try project.storeAsset(asset)
        _ = try writeTestRefPackBuild(
            in: root, slug: asset.slug, name: asset.name, role: .character, buildID: "v1", latentEdge: 32
        )
        var plan = ShotPlan(
            writtenShot: "A boat crosses the harbor.",
            routes: [ShotRoute(slug: asset.slug, buildID: "v1")],
            requestedSeconds: 5
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.7)
        let fit = try #require(NativeH3Shot(shot: shot, plan: plan, project: project))
        #expect(fit.referenceTokens == 256)
        #expect(fit.pictures == 1)
        var take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        let original = take.request
        #expect(try take.serverlessVariant == .ref2va)
        try fit.prepare(&take)
        #expect(try take.serverlessVariant == .nativeH3)
        #expect(take.request.controls["41.unet_name"] == .string(NativeH3Shot.checkpoint))
        #expect(take.request.controls["41.clip_name"] == .string(H3ImageGraph.encoder))
        #expect(take.request.controls["50.profile.feedforward_chunks"] == .int(8))
        #expect(take.request.controls["50.profile.attention_head_chunks"] == .int(1))
        #expect(take.request.controls["49.preset.sampler"] == .string("er_sde"))
        #expect(take.request.controls["49.preset.scheduler"] == .string("sgm_uniform"))
        #expect(take.request.seed == original.seed)
        #expect(take.request.beats == original.beats)
        #expect(take.request.referenceSections == original.referenceSections)
        let pins = Dictionary(uniqueKeysWithValues: take.requiredHubDigests.map {
            ($0, RenderHubFile(
                url: "https://huggingface.co/me/item/resolve/fixture/\($0)", sha256: $0, bytes: 100
            ))
        })
        let payload = try take.prepareHubTake(files: pins, directory: project.directory)
        let wire = ServerlessLifecycleWire(streams: [])
        let worker = RunPodServerless(key: "fixture", transport: wire, render: .nativeH3)
        #expect(try worker.submission(payload)["input"] == .object(payload))
        let other = RunPodServerless(key: "fixture", transport: wire, render: .ref2va)
        #expect(throws: RunPodServerless.SubmissionRejected.self) { try other.submission(payload) }
        let restored = try JSONDecoder().decode(TakeRecord.self, from: JSONEncoder().encode(take))
        #expect(try restored.serverlessVariant == .nativeH3)
        #expect(throws: StudioError.self) { try fit.prepare(&take) }

        plan.serverlessQuality = .maximum
        let saved = try JSONDecoder().decode(ShotPlan.self, from: JSONEncoder().encode(plan))
        #expect(saved.serverlessQuality == .maximum)
        #expect(NativeH3Shot(shot: shot, plan: saved, project: project) == nil)
        plan.serverlessQuality = .automatic
        for (key, value) in [
            "49.preset": "Pika Flex 6-step", "49.preset.sampler": "euler",
            "49.preset.scheduler": "simple", "50.profile": "custom",
        ] {
            var custom = plan
            custom.controls[key] = .string(value)
            #expect(NativeH3Shot(shot: shot, plan: custom, project: project) == nil)
        }
        plan.routes.append(ShotRoute(slug: "attached", method: .adapter))
        #expect(NativeH3Shot(shot: shot, plan: plan, project: project) == nil)
    }
}

extension RunPodServerlessTests {
    @Test func nativeQueueIsRegionBoundAndHasItsOwnRateAndTimeout() async throws {
        let route = ServerlessRenderRoute.nativeH3
        let image = try route.image()
        let config: JSONObject = [
            "image": .string(image),
            "env": .object(route.environment),
            "timeout": .int(1_150_000),
            "gpu": .object(["count": .int(1), "pools": .array([.string("ADA_32_PRO")])]),
            "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
            "dataCenterIds": .array(NativeH3Shot.locations.map(JSONValue.string)),
        ]
        let wire = RunPodWire([
            "GET api.runpod.io/v2/registries": (200, #"{"registries":[{"id":"a","name":"GHCR pull"}]}"#),
            "POST api.runpod.io/v2/templates": (200, #"{"id":"tpl"}"#),
            "POST api.runpod.io/graphql": (200, #"{"data":{"saveEndpoint":{"id":"queue"}}}"#),
            "GET api.runpod.io/v2/serverless/queue": (200, JSONValue.object(config).pythonDumps()),
            "GET api.runpod.io/v2/catalog/gpus": (200, """
            {"gpus":[{"pool":"BLACKWELL_96","price":{"serverless":3.69}},
                     {"pool":"ADA_32_PRO","price":{"serverless":1.89}}]}
            """),
        ])
        let client = RunPodServerless(key: "fixture", transport: wire, render: route)
        #expect(try await client.renderRate() == 1.89)
        let endpoint = try await client.ensureEndpoint(nil, image: image)
        try await client.verifyRenderEndpoint(endpoint, route: route)
        let requests = await wire.requests
        let template = try #require(requests.first(where: { $0.path.hasSuffix("/templates") })?.body)
        #expect(template["registry"] == .string("a"))
        #expect(template["public"] == .bool(false))
        #expect(template["startSsh"] == .bool(false))
        #expect(template["startJupyter"] == .bool(false))
        let graphql = try #require(requests.first(where: { $0.path.hasSuffix("/graphql") })?.body)
        let input = try #require(graphql["variables"]?.objectValue?["input"]?.objectValue)
        #expect(input["gpuIds"] == .string("ADA_32_PRO"))
        #expect(input["modelReferences"] == .array([.string(route.reference)]))
        #expect(input["locations"] == .string("EUR-IS-2,EUR-IS-1,EUR-NO-1"))
        #expect(input["executionTimeoutMs"] == .int(1_150_000))
        #expect(client.executionLimit == route.timeout)
        #expect(route.repo != ServerlessRenderRoute.ref2va.repo)
        #expect(route.revision != ServerlessRenderRoute.ref2va.revision)
        var changed = config
        changed["dataCenterIds"] = .array([])
        let drift = RunPodWire(["GET api.runpod.io/v2/serverless/queue": (
            200,
            JSONValue.object(changed).pythonDumps()
        )])
        let unsafe = RunPodServerless(key: "fixture", transport: drift, render: route)
        await #expect(throws: StudioError.self) { try await unsafe.verifyRenderEndpoint(endpoint, route: route) }
    }
}
