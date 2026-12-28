import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Writes a valid BExplains RefPack v1 build (visual images and optional audio)
/// under a project's reference library.
func writeTestRefPackBuild(
    in projectDirectory: URL,
    slug: String,
    name: String,
    role: ReferenceAssetRole,
    buildID: String = "build-1",
    description: String = "",
    imageCount: Int = 1,
    includeAudio: Bool = false,
    seedByte: UInt8 = 1,
    latentEdge: Int = 2,
    latentHeight: Int? = nil,
    tokensPerImage: Int = 256
) throws -> ReferenceAssetRecord {
    let buildDir = ReferenceAssetCatalog.folder(inProject: projectDirectory)
        .appendingPathComponent(slug, isDirectory: true)
        .appendingPathComponent(buildID, isDirectory: true)
    let refpackDir = buildDir.appendingPathComponent("refpack", isDirectory: true)
    try FileManager.default.createDirectory(at: refpackDir, withIntermediateDirectories: true)

    var artifacts: [ShotsMedia.ReferenceAssetArtifact] = []
    if imageCount > 0 {
        try artifacts.append(writeTestVisualRefPack(
            in: refpackDir, slug: slug, imageCount: imageCount, seedByte: seedByte, latentEdge: latentEdge,
            latentHeight: latentHeight ?? latentEdge, tokensPerImage: tokensPerImage
        ))
    }
    if includeAudio {
        try artifacts.append(writeTestAudioRefPack(in: refpackDir, slug: slug, seedByte: seedByte))
    }
    let receipt = ShotsMedia.ReferenceAssetReceipt(
        slug: slug,
        name: name,
        role: role,
        description: description,
        visualTokensRefPack: imageCount * tokensPerImage,
        audioTokens: includeAudio ? 8 : 0,
        artifacts: artifacts,
        createdAt: "2026-12-10T12:00:00Z"
    )
    try JSONEncoder().encode(receipt).write(to: buildDir.appendingPathComponent("receipt.json"))
    return ReferenceAssetRecord(receipt: receipt, buildDirectory: buildDir)
}

private func writeTestVisualRefPack(
    in refpackDir: URL, slug: String, imageCount: Int, seedByte: UInt8, latentEdge: Int,
    latentHeight: Int, tokensPerImage: Int
) throws -> ShotsMedia.ReferenceAssetArtifact {
    var tensors: [String: SafetensorsTensor] = [:]
    var entries: [JSONValue] = []
    for index in 0 ..< imageCount {
        let latentKey = "references.\(index).latent"
        let visionKey = "references.\(index).vision"
        let byte = seedByte &+ UInt8(index)
        tensors[latentKey] = SafetensorsTensor(
            dtype: "F32", shape: [1, 24, 1, latentHeight, latentEdge],
            data: Data(repeating: byte, count: 24 * latentHeight * latentEdge * 4)
        )
        tensors[visionKey] = SafetensorsTensor(
            dtype: "F32", shape: [1, 2, 2, 3], data: Data(repeating: byte, count: 12 * 4)
        )
        entries.append(.object([
            "kind": .string("image"), "latent_key": .string(latentKey), "vision_key": .string(visionKey),
        ]))
    }
    let manifest: JSONValue = .object([
        "format": .string("bexplains.refpack"), "version": .int(1),
        "name": .string(slug), "target": .string("h3"), "source_target": .string("h3_video"),
        "encoder_class": .string("minimax_h3.MiniMaxH3VideoVAE"), "entries": .array(entries),
    ])
    let packURL = refpackDir.appendingPathComponent("\(slug).safetensors")
    try SafetensorsFile(
        metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()],
        tensors: tensors
    ).write(to: packURL)
    let sizeBytes = try Data(contentsOf: packURL).count
    let digest = try RunArtifacts.sha256(of: packURL)
    return .init(
        kind: .refpackVisual,
        path: "refpack/\(slug).safetensors",
        entryCount: imageCount,
        entryKinds: Array(repeating: .image, count: imageCount),
        tokens: imageCount * tokensPerImage,
        sizeBytes: sizeBytes,
        sha256: digest
    )
}

private func writeTestAudioRefPack(
    in refpackDir: URL, slug: String, seedByte: UInt8
) throws -> ShotsMedia.ReferenceAssetArtifact {
    let key = "references.0.audio_latent"
    let tensor = SafetensorsTensor(
        dtype: "F32", shape: [1, 32, 2, 4], data: Data(repeating: seedByte, count: 32 * 2 * 4 * 4)
    )
    let manifest: JSONValue = .object([
        "format": .string("bexplains.refpack"), "version": .int(1),
        "name": .string("\(slug)-audio"), "target": .string("h3_video"), "source_target": .string("h3_video"),
        "encoder_class": .string("minimax_h3.MiniMaxH3AudioVAE"),
        "entries": .array([.object([
            "kind": .string("audio"), "audio_latent_key": .string(key), "ref_audio_t": .int(4),
            "duration_seconds": .double(0.1), "source_sample_rate": .int(32000), "vae_sample_rate": .int(32000),
        ])]),
    ])
    let audioURL = refpackDir.appendingPathComponent("\(slug)-audio.safetensors")
    try SafetensorsFile(
        metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()],
        tensors: [key: tensor]
    ).write(to: audioURL)
    let sizeBytes = try Data(contentsOf: audioURL).count
    let digest = try RunArtifacts.sha256(of: audioURL)
    return .init(
        kind: .refpackAudio,
        path: "refpack/\(slug)-audio.safetensors",
        entryCount: 1,
        entryKinds: [.audio],
        tokens: 8,
        sizeBytes: sizeBytes,
        sha256: digest
    )
}

@Suite("Production render input identity")
struct ShotInputReplayTests {
    @Test func refPacksAutoBundleAtReferenceSocketAndReuseTheirTextAutomatically() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var cast = project.newAsset(name: "Reader", role: .character)
        cast.description = "Slight young woman with a silver-tipped dark braid."
        try project.storeAsset(cast)
        let scene = try project.createScene(named: "Hall")
        let built = try writeTestRefPackBuild(
            in: root, slug: cast.slug, name: cast.name, role: .character,
            buildID: "v1", description: cast.description, imageCount: 1, includeAudio: true, seedByte: 7
        )
        let route = ShotRoute(slug: cast.slug, method: .refpack, buildID: built.buildDirectory.lastPathComponent)
        let plan = ShotPlan(routes: [route])
        let context = try project.renderContext(scene: scene, shot: scene.shots[0], plan: plan)
        #expect(context.references?.allValidNativeTags == ["<Picture 1>", "<Audio 1>", "<Subject 1>"])
        #expect(context.references?.groups.first?.description == cast.description)

        let inputs = try project.freezeRoutes(plan.routes, adapterFolder: { _ in throw CancellationError() })
        #expect(inputs.map(\.role) == ["refpack"])
        let bundledURL = root.appendingPathComponent(inputs[0].retainedPath)
        #expect(bundledURL.lastPathComponent.hasSuffix(ReferenceAssetPaths.referencesSuffix))
        let header = try SafetensorsHeader.read(at: bundledURL)
        let rawMeta = try #require(header.metadata[ReferenceAssetSafetensors.referencesMetaKey])
        #expect(rawMeta.contains(cast.description))

        var shot = scene.shots[0]
        shot.prompt = ShotPrompt(text: "The reader enters.", sceneRevision: scene.revision, writtenBy: "test")
        var withStaleAdvanced = plan
        withStaleAdvanced.controls["35.reference_sections"] = .string("Stale conflicting definition.")
        let request = try withStaleAdvanced.request(
            for: shot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled(), referenceMap: context.references
        )
        #expect(request.controls["192.item_1"]?.stringValue == "refpack: " + bundledURL.lastPathComponent)
        #expect(request.controls["41.unet_name"]?.stringValue == ShotPlan.referenceCheckpoint)
        let sections = try #require(request.controls["35.reference_sections"]?.stringValue)
        #expect(sections.contains("subject_definitions:"))
        #expect(sections.components(separatedBy: cast.description).count == 2)
        #expect(sections.contains("<Subject 1> is the person shown in <Picture 1>."))
        #expect(sections.contains("<Audio 1> supplies an audio reference for <Subject 1>."))
        #expect(sections.contains("summary: [reference generation] <Subject 1>."))
        #expect(!sections.contains("Stale conflicting definition."))
        #expect(sections.contains("retention_analysis:"))

        // A cut in the action changes nothing here, and a summary someone wrote is sent as it is.
        let action = "[Shot 1] The reader enters. [Shot 2] At 00:02.500, the camera cuts to the open book."
        let own = "[reference generation] Two shots: <Subject 1> enters, then reads."
        for (text, summary) in [
            (action, "[reference generation] <Subject 1>."),
            ("summary: \(own)\n\ndetailed_description: \(action)", own),
        ] {
            let edited = ShotPlan(writtenShot: text, routes: [route])
            let sent = try edited.request(
                for: shot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled(), referenceMap: context.references
            )
            let fields = try #require(sent.controls["35.reference_sections"]?.stringValue)
            #expect(fields.contains("summary: \(summary)\n"))
            #expect(!fields.contains("continuous shot"))
        }

        let plain = try ShotPlan().request(for: shot, id: UUID(), seed: 2, inputs: [], graph: .bundled())
        #expect(plain.controls["41.unet_name"]?.stringValue == "minimax_h3_fl2va_pruned_bf16.safetensors")
    }

    @Test func knownOutputOnPersistentDiskUsesOnlyTheOriginalAgentsFileRoute() async throws {
        let origin = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: origin) }
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        let destination = origin.appendingPathComponent("saved.mov")
        let body = Data("saved movie".utf8)
        let downloader = FakeDownloader(["comfy-output": body])
        let agent = try PodAgentClient(
            baseURL: #require(URL(string: "https://original-agent.invalid")), token: "fixture",
            transport: GPUTransport(), downloader: downloader
        )
        let output = CockpitComfyMovie(filename: "image + audio.mov", subfolder: "shot/one", type: "output")
        try await agent.downloadComfyOutput(output, to: destination)
        let requests = await downloader.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        let url = try #require(request.url)
        #expect(url.host == "original-agent.invalid" && url.path == "/comfy-output")
        #expect(url.absoluteString.contains("%2B"))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(try Data(contentsOf: destination) == body)
    }

    @MainActor @Test func replayRestoresAutoBundledRefPackAndExactRetrievedRunWeightAfterBothChange() throws {
        let root = temporaryTestDirectory(), adapter = temporaryTestDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: adapter)
        }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Station")
        var shot = scene.shots[0]
        shot.prompt = ShotPrompt(text: "A reader waits.", sceneRevision: scene.revision, writtenBy: "test")
        var reader = project.newAsset(name: "Reader", role: .character)
        let adapterID = UUID()
        reader.adapterID = adapterID
        try project.storeAsset(reader)
        var room = project.newAsset(name: "Station", role: .location)
        room.description = "Vaulted stone station concourse with arched iron ribs."
        try project.storeAsset(room)
        let roomBuild = try writeTestRefPackBuild(
            in: root, slug: room.slug, name: room.name, role: .location,
            buildID: "v1", description: room.description, imageCount: 1, seedByte: 11
        )
        let manager = FileManager.default
        let name = "weights.safetensors"
        var history = ProjectTrainingRecord()
        for runID in ["chosen", "newer"] {
            let folder = adapter.appendingPathComponent("results/\(runID)")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let checkpoint = folder.appendingPathComponent(name)
            try Data(runID.utf8).write(to: checkpoint)
            let file = try RunFile(path: name, size: runID.utf8.count, sha256: RunArtifacts.sha256(of: checkpoint))
            history.runs.append(TrainingRun(
                runID: runID, trainer: "aitoolkit", datasetRepo: "fixture", datasetContainsVideo: false,
                paramsJSON: JSONValue.object(["base_model": .string(GPUWorkspace.h3BaseModel)]).pythonDumpsData(),
                volumeID: "test", startedAt: Date(), updatedAt: Date(), checkpoints: [file], localFolder: folder.path,
                podSpendAtStart: 0
            ))
        }
        try history.save(to: adapter)
        let routes = [
            ShotRoute(slug: reader.slug, method: .adapter, strength: 0.6, runID: "chosen", checkpoint: name),
            ShotRoute(slug: room.slug, method: .refpack, buildID: roomBuild.buildDirectory.lastPathComponent),
        ]
        let inputs = try project.freezeRoutes(routes, adapterFolder: { id in
            #expect(id == adapterID)
            return adapter
        })
        #expect(inputs.map(\.role) == ["adapter", "refpack"])
        #expect(inputs[0].sourceID == "\(adapterID)/chosen/\(name)")
        #expect(inputs[0].checkpointVerified == true)
        let originalBundleBytes = try Data(contentsOf: root.appendingPathComponent(inputs[1].retainedPath))
        let originalID = UUID()
        let request = try ShotPlan(routes: routes)
            .request(for: shot, id: originalID, seed: 114, inputs: inputs, graph: .bundled())
        var original = TakeRecord(
            takeID: originalID,
            shotID: shot.id,
            sceneRevision: scene.revision,
            request: request,
            inputs: inputs
        )
        original.request.submittedPath = "submitted.json"
        original.inputs[0].stagedName = "original-staged-model"
        try Data("new weight".utf8).write(to: adapter.appendingPathComponent("results/chosen/\(name)"))
        #expect(throws: StudioError.self) { try project.freezeRoutes(routes, adapterFolder: { _ in adapter }) }
        let roomPack = try #require(roomBuild.artifactURL(for: .refpackVisual))
        try Data("tampered pack".utf8).write(to: roomPack)
        let replay = try project.replay(original)
        #expect(replay.id != original.id)
        #expect(replay.parentTakeID == original.id)
        #expect(replay.request.seed == 114)
        #expect(replay.request.controls["15.run_name"]?.stringValue == replay.id.uuidString)
        #expect(replay.inputs.map(\.digest) == inputs.map(\.digest))
        #expect(replay.request.submittedPath == nil && replay.inputs[0].stagedName == nil)
        #expect(try replay.inputs.map { try Data(contentsOf: root.appendingPathComponent($0.retainedPath)) }
            == [Data("chosen".utf8), originalBundleBytes])
        try Data("damaged".utf8).write(to: root.appendingPathComponent(inputs[0].retainedPath))
        #expect(throws: StudioError.self) { try project.replay(original) }
        try manager.removeItem(at: adapter.appendingPathComponent("results/chosen/\(name)"))
        #expect(throws: StudioError.self) { try project.freezeRoutes(routes, adapterFolder: { _ in adapter }) }
    }
}
