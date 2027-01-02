import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct NativeH3SequenceTests {
    @Test func repackagedWorkersFindPreviousPreparations() throws {
        let inputs: JSONObject = ["shots_json": .string(#"[{"text":"Water","seed_offset":1}]"#)]
        let path = try NativeH3Cache.path([
            "graph": .object(["35": .object(["inputs": .object(inputs)])]),
            "assets": .object(["boat": .object(["sha256": .string("one")])]),
        ])
        // The same input on the original standalone worker.
        #expect(path == "encoded/ad26896563c28bf00487f08842a3826f6bcae0f6561a0f12b3f1d37c53ad4e88.safetensors")
    }

    @Test func reuseOnlyChangesOutputIdentityAndRandomStreams() throws {
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(
            for: .init(scene: "Cross the bay.", seconds: 5, shotCount: 1, seed: 201),
            stage: .generateOnly, branches: [.manualPrompts],
            overrides: [.init(node: "35", input: "shots_json"): .string(#"[{"text":"Water","seed_offset":1}]"#)]
        )
        var draft = H3CockpitGraph.Draft(nodes)
        func path(_ digest: String, _ url: String) throws -> String {
            try NativeH3Cache.path([
                "graph": .object(draft.nodes),
                "assets": .object(["boat": .object(["sha256": .string(digest), "url": .string(url)])]),
            ])
        }
        let first = try path("one", "old")
        draft.set("15", "seed", .int(202))
        draft.set("15", "run_name", .string(UUID().uuidString))
        draft.set("71", "base_seed", .int(203))
        draft.set("35", "shots_json", .string(#"[{"seed_offset":55,"text":"Water"}]"#))
        #expect(try path("one", "renewed") == first)
        #expect(try path("two", "old") != first)
        draft.set("35", "shots_json", .string(#"[{"text":"Sand"}]"#))
        #expect(try path("one", "old") != first)
        draft.set("35", "shots_json", .string(#"[{"text":"Water"}]"#))
        draft.set("71", "width", .int(777))
        #expect(try path("one", "old") != first)
    }

    @Test func sequenceStopsAtFirstIneligibleShot() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Sea")
        scene.shots[0].frameCount = 124
        scene.shots[0].canvas = ShotCanvas(width: 640, height: 1120)
        let boat = project.newAsset(name: "Boat", role: .character)
        try project.storeAsset(boat)
        _ = try writeTestRefPackBuild(
            in: root, slug: boat.slug, name: boat.name, role: .character, buildID: "boat", latentEdge: 32
        )
        var plan = ShotPlan(
            writtenShot: "Sail.",
            routes: [.init(slug: boat.slug, buildID: "boat")],
            requestedSeconds: 5
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.7)
        for i in 1 ... 3 {
            var shot = scene.shots[0]
            shot.id = "shot-\(i)"
            scene.shots.append(shot)
            var item = plan
            if i == 2 { item.serverlessQuality = .maximum }
            try project.savePlan(item, sceneID: scene.id, shotID: shot.id)
        }
        let choices = NativeH3Plan.sequence(
            from: scene.shots[0], draft: plan, scene: scene, project: project, edit: SceneEdit(),
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(choices.map(\.shot.id) == scene.shots.prefix(2).map(\.id))
    }

    @Test func shotsPreparedTogetherKeepTheReviewedOrderAndStopTogether() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let first = try project.createScene(named: "Sea")
        let session = makeTestSession()
        session.rewriteShortShotPrompts = false
        session.production = project
        session.openScene(first.id)
        let store = try #require(session.sceneShots)
        var scene = first
        scene.shots[0].frameCount = 124
        for i in 1 ... 5 {
            var shot = scene.shots[0]
            shot.id = "shot-\(i)"
            scene.shots.append(shot)
        }
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)
        for (index, shot) in scene.shots.enumerated() {
            let plan = ShotPlan(writtenShot: "Sail \(index).", requestedSeconds: 5)
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        let plans = try NativeH3Plan.sequence(
            from: scene.shots[0], draft: project.plan(sceneID: scene.id, shot: scene.shots[0], scene: scene),
            scene: scene, project: project, edit: SceneEdit(), adapterFolder: { _ in throw CancellationError() }
        )
        try #require(plans.count == 6)
        let review = NativeH3Review(plans: plans, owner: "artist", reroll: nil, publication: nil)
        let takes = try await session.prepareNativeTakes(review, project: project, scene: scene, store: store)
        #expect(takes.map(\.shotID) == scene.shots.map(\.id))

        // One changed shot holds back the whole sequence.
        let changed = ShotPlan(writtenShot: "Anchor.", requestedSeconds: 5)
        try project.savePlan(changed, sceneID: scene.id, shotID: "shot-3")
        await #expect(throws: StudioError.self) {
            try await session.prepareNativeTakes(review, project: project, scene: scene, store: store)
        }
    }

    @Test func onlyAnAcknowledgedRenderCanOverlapAndItMustFinishBeforeHandoff() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let render = try #require(URL(string: "https://api.runpod.ai/v2/render"))
        let encode = try #require(URL(string: "https://api.runpod.ai/v2/prepare"))
        var previous = ComputeJob(kind: .render, origin: root, state: .submitted)
        previous.externalEndpoint = render
        previous.request = .productionTake(sceneID: "scene", shotID: "a")
        var next = ComputeJob(kind: .render, origin: root)
        next.bookmark = Data()
        next.request = .productionTake(sceneID: "scene", shotID: "b")
        let list = ComputeJobList(records: [previous, next])
        list.resolveBookmark = { _ in root }
        func dispatch() throws {
            try list.dispatch(
                next.id,
                podID: nil,
                external: encode,
                ceiling: nil,
                spend: nil,
                preparingAfter: previous.id
            )
        }
        #expect(throws: CancellationError.self) { try dispatch() }
        try list.update(previous.id, state: .running, remoteID: "render-job")
        list.nativeStops.insert(previous.id)
        #expect(throws: CancellationError.self) { try dispatch() }
        list.nativeStops.remove(previous.id)
        try dispatch()
        try list.beginServerlessSubmission(next.id, lifetime: 60)
        try list.update(next.id, state: .submitted, remoteID: "encoder-job")
        #expect(throws: CancellationError.self) {
            try list.advanceToRenderer(next.id, encoderJob: "encoder-job", endpoint: render)
        }
        try list.update(previous.id, state: .done)
        try list.advanceToRenderer(next.id, encoderJob: "encoder-job", endpoint: render)
        let row = try #require(list.records.last)
        #expect(row.remoteID == nil && row.externalEndpoint == render && row.state == .preparing)
        #expect(row.serverlessExpiry != nil)
        try list.beginServerlessSubmission(next.id, lifetime: 300)
        #expect((list.records.last?.serverlessExpiry?.timeIntervalSinceNow ?? 0) > 200)
    }

    @Test func distinctWorkerRolesAndRateLimits() throws {
        let encoder = ServerlessRenderRoute.h3Encoder
        let renderer = ServerlessRenderRoute.h3Renderer
        #expect(encoder.environment["H3_ROLE"] == .string("encoder"))
        #expect(renderer.environment["H3_ROLE"] == .string("renderer"))
        #expect(encoder.pool == "ADA_24" && encoder.timeout == 330 && encoder.maximumRate == 1.5)
        #expect(renderer.pool == "ADA_32_PRO" && renderer.timeout == 1800)
        let combined = ServerlessRenderRoute.nativeH3
        let images = try [combined, encoder, renderer].map { try $0.image() }
        #expect(Set(images).count == 3)
        #expect(images.allSatisfy { $0.contains("@sha256:") })
        #expect(Set([combined, encoder, renderer].map(\.repo)).count == 3)
        #expect(Set([combined, encoder, renderer].map(\.revision)).count == 3)
        #expect(encoder.repo.hasSuffix("-qwen-encoder-nvfp4"))
        #expect(renderer.repo.hasSuffix("-renderer-int8"))
        #expect(Set(ServerlessRenderRoute.allCases.map(\.name)).count == ServerlessRenderRoute.allCases.count)
    }

    @Test func sequenceChecksBothPhysicalCachesBeforeDispatch() async throws {
        func path(_ route: ServerlessRenderRoute) -> String {
            "huggingface.co/\(route.repo)/resolve/\(route.revision)/inventory.json"
        }
        let identity = "huggingface.co/api/whoami-v2"
        let wire = RunPodWire([
            "GET \(identity)": (200, #"{"auth":{"accessToken":{"role":"read"}}}"#),
            "HEAD \(path(.h3Renderer))": (200, ""),
            "HEAD \(path(.h3Encoder))": (200, ""),
        ])
        let hub = RenderHub(token: "fixture", transport: wire)
        _ = try await hub.access(to: .h3Renderer, privateInputs: true)
        #expect(await wire.requests.map(\.path) == [identity, path(.h3Renderer), path(.h3Encoder)])
    }

    @Test(arguments: [true, false])
    func refusesFullCacheOnSplitEndpoint(saved: Bool) async throws {
        let route = ServerlessRenderRoute.h3Renderer
        let image = try route.image()
        let template: JSONObject = ["id": .string("tpl"), "isPublic": .bool(false), "imageName": .string(image)]
        let queue: JSONObject = [
            "id": .string("existing"), "name": .string(route.name), "template": .object(template),
            "templateId": .string("tpl"),
            "modelReferences": .array([.string(ServerlessRenderRoute.nativeH3.reference)]),
        ]
        let response: JSONValue =
            .object(["data": .object(["myself": .object(["endpoints": .array([.object(queue)])])])])
        let wire = RunPodWire([
            "POST api.runpod.io/graphql": (200, response.pythonDumps()),
            "GET api.runpod.io/v2/serverless/existing": (200, "{}"),
        ])
        let client = RunPodServerless(key: "fixture", transport: wire, render: route)
        let prior = RunPodServerless.Endpoint(endpointID: "existing", templateID: "tpl", image: image)
        await #expect(throws: StudioError.self) { try await client.ensureEndpoint(saved ? prior : nil, image: image) }
        #expect(await wire.requests.last?.path == "api.runpod.io/graphql")
        #expect(await wire.requests.count == (saved ? 2 : 1))
    }

    @Test func previousImagesOnlyRecoverTheMatchingRole() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        let gpu = session.gpu
        gpu.provider = RunPodProvider(key: "rpa_first", transport: RunPodWire([:]))
        let previous: [(ServerlessRenderRoute, String)] = [
            (.h3Encoder, "native-h3-encoder-4090-v2"),
            (.h3Renderer, "native-h3-renderer-5090-v2"),
            (.nativeH3, "native-h3-ref2va-v2-5090"),
        ]
        for (route, name) in previous {
            let key = "ConceptStudio.render.\(gpu.runpodKeyFingerprint).\(name).\(route.revision)"
            let old = RunPodServerless.Endpoint(endpointID: name, templateID: "tpl", image: "old")
            try gpu.preferences.set(JSONEncoder().encode(old), forKey: key)
            #expect(gpu.renderEndpoint(route) == nil)
            #expect(gpu.receiptEndpoint(old.queueURL, route: route) == old)
            for (other, _) in previous where other != route {
                #expect(gpu.receiptEndpoint(old.queueURL, route: other) == nil)
            }
        }
    }

    @Test func oldQueueIsOnlyForRecoveryOnTheOriginalAccount() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        let wire = RunPodWire([:])
        session.gpu.provider = RunPodProvider(key: "rpa_first", transport: wire)
        let gpu = session.gpu
        let key = "ConceptStudio.render.\(gpu.runpodKeyFingerprint).native-h3-encoder-4090."
            + ServerlessRenderRoute.nativeH3.revision
        let old = RunPodServerless.Endpoint(endpointID: "previous", templateID: "tpl", image: "old")
        let new = RunPodServerless.Endpoint(endpointID: "current", templateID: "tpl2", image: "new")
        try gpu.preferences.set(JSONEncoder().encode(old), forKey: key)
        #expect(gpu.renderEndpoint(.h3Encoder) == nil)
        try gpu.preferences.set(JSONEncoder().encode(new), forKey: gpu.renderEndpointKey(.h3Encoder))
        #expect(gpu.renderEndpoint(.h3Encoder) == new)
        #expect(gpu.receiptEndpoint(old.queueURL) == old)
        #expect(gpu.receiptEndpoint(old.queueURL, route: .h3Encoder) == old)
        #expect(gpu.receiptEndpoint(old.queueURL, route: .h3Renderer) == nil)
        gpu.provider = RunPodProvider(key: "rpa_other", transport: wire)
        #expect(gpu.receiptEndpoint(old.queueURL) == nil)
    }

    @Test func restoredTakeRerollReusesPreparedInput() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Test")
        scene.shots[0].frameCount = 124
        scene.shots[0].canvas = ShotCanvas(width: 640, height: 1120)
        let shot = scene.shots[0]
        let boat = project.newAsset(name: "Boat", role: .character)
        try project.storeAsset(boat)
        _ = try writeTestRefPackBuild(
            in: root,
            slug: boat.slug,
            name: boat.name,
            role: .character,
            buildID: "one",
            latentEdge: 32
        )
        var plan = ShotPlan(
            writtenShot: "Cross the bay.",
            routes: [.init(slug: boat.slug, buildID: "one")],
            fixedSeed: 123,
            requestedSeconds: 5
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.7)
        let fit = try #require(NativeH3Shot(shot: shot, plan: plan, project: project))
        var take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), adapterFolder: { _ in throw CancellationError() }
        )
        try fit.prepare(&take)
        let pins = Dictionary(uniqueKeysWithValues: take.requiredHubDigests.map {
            ($0, RenderHubFile(url: "https://example.invalid/pack", sha256: $0, bytes: 100))
        })
        let path = try NativeH3Cache.path(take.prepareHubTake(files: pins, directory: root))
        _ = try project.publishNewTake(take, sceneID: scene.id)
        let saved = try project.attempt(take, sceneID: scene.id)
        var reroll = try project.nativeReroll(saved, sceneID: scene.id, plan: plan)
        #expect(reroll.id != take.id && reroll.parentTakeID == take.id)
        #expect(reroll.request.seed != take.request.seed)
        #expect(reroll.request.controls["15.seed"] == .int(reroll.request.seed))
        #expect(reroll.request.beats == take.request.beats)
        #expect(try NativeH3Cache.path(reroll.prepareHubTake(files: pins, directory: root)) == path)
    }

    @Test(arguments: [false, true])
    func discoversExistingPrivateWorkerBeforeCreatingAnother(onEarlierImage: Bool) async throws {
        let route = ServerlessRenderRoute.h3Encoder
        let image = try route.image()
        let earlier = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-encoder-0@sha256:0"
        let template: JSONObject = [
            "id": .string("tpl"), "isPublic": .bool(false), "imageName": .string(onEarlierImage ? earlier : image),
        ]
        let queue: JSONObject = [
            "id": .string("existing"), "name": .string(route.name), "template": .object(template),
            "templateId": .string("tpl"), "modelReferences": .array([.string(route.reference)]),
        ]
        let response: JSONValue =
            .object(["data": .object(["myself": .object(["endpoints": .array([.object(queue)])])])])
        let config: JSONValue = .object([
            "image": .string(image), "env": .object(route.environment(readsHub: true)), "timeout": .int(330_000),
            "gpu": .object(["count": .int(1), "pools": .array([.string(route.pool)])]),
            "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
            "dataCenterIds": .array(NativeH3Shot.locations.map(JSONValue.string)),
        ])
        let wire = RunPodWire([
            "POST api.runpod.io/graphql": (200, response.pythonDumps()),
            "GET api.runpod.io/v2/serverless/existing": (200, config.pythonDumps()),
            "PATCH api.runpod.io/v2/templates/tpl": (200, "{}"),
        ])
        let client = RunPodServerless(key: "fixture", transport: wire, render: route)
        let endpoint = try await client.ensureEndpoint(nil, image: image)
        #expect(endpoint.endpointID == "existing")
        let changes = await wire.requests.filter { $0.method != "GET" && !$0.path.hasSuffix("/graphql") }
        #expect(changes.map(\.method) == (onEarlierImage ? ["PATCH"] : []))
    }
}
