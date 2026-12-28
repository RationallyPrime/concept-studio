import ConceptCore
@testable import ConceptStudio
import Foundation
import Observation
import Testing

@MainActor @Suite("Private Serverless staging for local shot inputs")
struct LocalTakeStagingTests {
    private struct Shot {
        let take: TakeRecord
        let guide: TakeInput
        let frame: TakeInput
        let adapter: TakeInput
    }

    private func shot(
        in root: URL, guideBytes: Int = 7 * 1024 * 1024, frameBytes: Int = 256,
        guideExtension: String = "mp4"
    ) throws -> Shot {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func input(
            _ name: String, _ role: String, _ field: H3CockpitFieldAddress, _ bytes: Int, _ value: UInt8
        ) throws -> TakeInput {
            let url = root.appendingPathComponent(name)
            try Data(repeating: value, count: bytes).write(to: url)
            return try TakeInput(
                role: role, slot: role, strength: role == "adapter" ? 0.75 : nil, socket: field,
                digest: RunArtifacts.sha256(of: url), retainedPath: name
            )
        }
        let guide = try input(
            "guide." + guideExtension, "controlVideo", .init(node: "100", input: "video"), guideBytes, 17
        )
        let frame = try input("start.png", "startFrame", .init(node: "88", input: "image"), frameBytes, 27)
        let adapter = try input("local.safetensors", "adapter", CockpitLoRAValues.rows, 128, 37)
        let graph = try H3CockpitGraph.bundled().prompt(
            for: .init(scene: "A ball rolls.", seconds: 5, shotCount: 1, seed: 1),
            stage: .generateOnly, branches: [.manualPrompts, .startFrame, .controlVideo],
            overrides: [
                .init(node: "35", input: "shots_json"): .string(#"[{"text":"A ball rolls.","seconds":5}]"#),
                .init(node: "88", input: "image"): .string(frame.retainedPath),
                .init(node: "100", input: "video"): .string(guide.retainedPath),
            ]
        )
        let take = TakeRecord(
            takeID: UUID(), shotID: "ball", sceneRevision: 1,
            request: .init(recipeID: .clip, seed: 1, expectedFrameCount: 124, graph: graph),
            inputs: [guide, adapter, frame]
        )
        return Shot(take: take, guide: guide, frame: frame, adapter: adapter)
    }

    @Test func oversizedGuideAndUnpublishedAdapterArePinnedWithoutExposingInlineMedia() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let fixture = try shot(in: root)
        var take = fixture.take
        let remote = RefPackTestHub()
        let reader = RenderHub(token: "read", transport: remote)
        let existing = try await reader.pin(&take, in: project, repositories: [], allowLocalAdapters: true) { _ in
            Issue.record("No RefPacks are part of this take.")
            return []
        }
        #expect(existing.isEmpty)
        let files = try take.privateTakeFiles(in: root, pins: existing)
        #expect(files.map(\.sha256) == [fixture.adapter.digest, fixture.guide.digest])
        let repo = try RepoID("artist/conceptstudio-takes")
        let publisher = HubClient(token: "write", transport: remote)
        let origins = try await RefPackPublishing.publishFiles(
            files, repo: repo, client: publisher, message: "Stage approved shot inputs"
        )
        let uploads = try await reader.resolve(Set(files.map(\.sha256)), repositories: [], origins: origins)
        #expect(remote.uploads == 2 && remote.commitCount == 1)
        let pins = uploads.filter { take.requiredHubDigests.contains($0.key) }
        let payload = try take.prepareHubTake(files: pins, directory: root, transfers: uploads)
        let assets = try #require(payload["assets"]?.objectValue)
        let guide = fixture.guide.digest + ".mp4"
        let model = "conceptstudio/" + fixture.adapter.digest + ".safetensors"
        #expect(assets.count == 3)
        #expect(assets[guide] == uploads[fixture.guide.digest]?.value)
        #expect(assets[model] == uploads[fixture.adapter.digest]?.value)
        #expect(take.request.controls["100.video"] == .string(guide))
        let rows = try #require(take.request.controls["155.loras"]?.objectValue?["__value__"]?.arrayValue)
        #expect(rows.first?.objectValue?["name"] == .string(model))
        #expect(rows.first?.objectValue?["strength"]?.doubleValue == 0.75)
        #expect(take.inputs[1].checkpointVerified == true)
        #expect(take.execution.hubFiles == pins && pins.count == 1)
        let start = try #require(assets[fixture.frame.digest + ".png"]?.objectValue)
        #expect(start["url"] == nil && start["sha256"] == .string(fixture.frame.digest))
        #expect(start["data"] == .string(Data(repeating: 27, count: 256).base64EncodedString()))
        let client = RunPodServerless(key: "unused", transport: remote, render: .fl2va)
        let body = try client.submission(payload)
        #expect(JSONValue.object(body).pythonDumpsData().count < RunPodServerless.maxRequestBytes)
        let saved = try JSONEncoder().encode(take)
        #expect(saved.range(of: Data(Data(repeating: 27, count: 256).base64EncodedString().utf8)) == nil)
    }

    private func timedStill(in root: URL, ext: String, bytes: Int) throws -> TakeRecord {
        let fixture = try shot(in: root, guideBytes: bytes, guideExtension: ext)
        let input = TakeInput(
            role: "anchor", slot: "Timed guide", socket: ShotAnchor.picture,
            digest: fixture.guide.digest, retainedPath: fixture.guide.retainedPath
        )
        var take = fixture.take
        take.inputs = [input]
        take.request.graph = try ShotAnchor(start: 18, length: 1, inputs: [input]).connect(to: take.request.graph)
        return take
    }

    @Test(arguments: ["JPEG", "jpg", "WebP"])
    func oversizedTimedPicturesUsePrivateTransfers(_ ext: String) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = 7 * 1024 * 1024
        var take = try timedStill(in: root, ext: ext, bytes: bytes)
        let digest = try #require(take.inputs.first?.digest)
        let name = digest + "." + ext.lowercased()
        let files = try take.privateTakeFiles(in: root, pins: [:])
        #expect(files.map(\.path) == [name])
        let revision = String(repeating: "a", count: 40)
        let pin = RenderHubFile(
            url: "https://huggingface.co/datasets/artist/takes/resolve/" + revision + "/" + name,
            sha256: digest, bytes: bytes
        )
        let payload = try take.prepareHubTake(files: [:], directory: root, transfers: [digest: pin])
        #expect(payload["assets"]?.objectValue?[name] == pin.value)
        #expect(take.request.controls["anchor-still.image"] == .string(name))
        #expect(take.request.controls["71.anchor_frame"] == .int(18))
    }

    @Test(arguments: [256, 7 * 1024 * 1024])
    func previouslySavedUnsupportedTimedPictureFailsBeforeUploadOrSubmission(_ bytes: Int) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var take = try timedStill(in: root, ext: "heic", bytes: bytes)
        let failure = try #require(throws: StudioError.self) { try take.privateTakeFiles(in: root, pins: [:]) }
        #expect(failure.localizedDescription.contains("timed picture"))
        #expect(throws: StudioError.self) { try take.prepareHubTake(files: [:], directory: root) }
    }

    @Test func combinedEnvelopeReservesGraphAndRefPackLayoutAndDeduplicatesTheUpload() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try shot(in: root, guideBytes: 4_000_000, frameBytes: 2_750_000)
        var take = fixture.take
        take.inputs = [fixture.guide, fixture.frame]
        #expect(try take.privateTakeFiles(in: root, pins: [:]).isEmpty)
        // Each guide fits separately. The bundle header consumes the rest of the combined envelope.
        take.inputs.append(TakeInput(
            role: "refpack", slot: "setting", socket: .init(node: "192", input: "item_1"),
            digest: String(repeating: "a", count: 64), retainedPath: "not-uploaded",
            bundleLayout: .init(header: Data(count: 512 * 1024), parts: [:])
        ))
        take.inputs.append(fixture.guide)
        let uploads = try take.privateTakeFiles(in: root, pins: [:])
        #expect(uploads.map(\.sha256) == [fixture.guide.digest])
    }

    @Test func pinnedAdaptersAndSmallGuidesNeverAskForPublishingAccess() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try shot(in: root, guideBytes: 512)
        let session = makeTestSession(computeURL: root.appendingPathComponent("compute.json"))
        let auth = HuggingFaceAuthFixture()
        session.huggingFace = huggingFaceTestConnection(HuggingFaceTestSecrets(), auth)
        let pin = RenderHubFile(
            url: "https://huggingface.co/artist/model/resolve/" + String(repeating: "a", count: 40) +
                "/model.safetensors",
            sha256: fixture.adapter.digest, bytes: 128
        )
        try FileManager.default.removeItem(at: root.appendingPathComponent(fixture.adapter.retainedPath))
        let transfers = try await session.stageLocalTakeFiles(
            fixture.take, directory: root, pins: [pin.sha256: pin],
            hub: RenderHub(token: "read", transport: RefPackTestHub()), account: session.gpu.runpodKeyFingerprint
        )
        #expect(transfers.isEmpty && session.pendingPrompt == nil)
        #expect(await auth.requests.isEmpty)
    }

    @Test(arguments: ["decline", "cancelTask", "differentRunPod", "differentPublisher", "fileChanged"])
    func consentIsSpecificToTheReviewedFilesAndAccounts(_ decision: String) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try shot(in: root)
        let secrets = HuggingFaceTestSecrets(["huggingface": "saved-manual"])
        let auth = HuggingFaceAuthFixture()
        let session = makeTestSession(secrets: secrets, computeURL: root.appendingPathComponent("compute.json"))
        session.huggingFace = huggingFaceTestConnection(secrets, auth)
        let remote = RefPackTestHub()
        session.gpu.provider = RunPodProvider(key: "first", transport: remote)
        let account = session.gpu.runpodKeyFingerprint
        let presentedOrFinished = AsyncGate()
        _ = withObservationTracking { session.pendingPrompt } onChange: {
            Task { await presentedOrFinished.open() }
        }
        let waiting = Task {
            try await session.stageLocalTakeFiles(
                fixture.take, directory: root, pins: [:], hub: RenderHub(token: "read", transport: remote),
                account: account
            )
        }
        defer { waiting.cancel() }
        Task { _ = await waiting.result; await presentedOrFinished.open() }
        await presentedOrFinished.wait()
        let prompt = try #require(session.pendingPrompt)
        guard case .stageRenderFiles = prompt.kind else {
            Issue.record("Expected consent before staging local files.")
            return
        }
        #expect(prompt.message.contains("manual-user/conceptstudio-takes"))
        #expect(prompt.message.contains("private") && prompt.message.contains("controlVideo"))
        #expect(prompt.message.contains("adapter") && !prompt.message.contains("startFrame"))
        #expect(!prompt.message.contains(root.path) && !prompt.message.contains("saved-manual"))
        #expect(!prompt.confirmIsDefault)
        #expect(remote.uploads == 0 && session.compute.jobs.records.isEmpty)
        switch decision {
        case "cancelTask": waiting.cancel()
        case "decline": session.answer(prompt, .cancel)
        default:
            if decision == "differentRunPod" { session.gpu.provider = RunPodProvider(key: "second", transport: remote) }
            if decision == "differentPublisher" { _ = await session.huggingFace.signOut() }
            // This path has no injectable publisher. Never run a real upload, even if an account guard regresses.
            try Data(repeating: 18, count: 128).write(to: root.appendingPathComponent(fixture.adapter.retainedPath))
            session.answer(prompt, .confirm)
        }
        do {
            _ = try await waiting.value
            Issue.record("The unapproved transfer was accepted.")
        } catch is CancellationError {
            #expect(["decline", "cancelTask", "differentPublisher"].contains(decision))
        } catch {
            let text = error.localizedDescription
            if decision == "differentRunPod" {
                #expect(text.contains("RunPod account changed"))
            } else {
                #expect(decision == "fileChanged" && text.contains("original bytes"))
            }
        }
        #expect(session.pendingPrompt == nil && session.compute.jobs.records.isEmpty)
        #expect(remote.uploads == 0 && remote.commitCount == 0)
    }

    @Test func missingPublisherAndUnsupportedOrModifiedLocalInputsFailBeforeConsent() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = makeTestSession(computeURL: root.appendingPathComponent("compute.json"))
        session.huggingFace = huggingFaceTestConnection(HuggingFaceTestSecrets(), HuggingFaceAuthFixture())
        let fixture = try shot(in: root, guideExtension: "txt")
        var take = fixture.take
        #expect(throws: StudioError.self) { try take.privateTakeFiles(in: root, pins: [:]) }
        take.inputs = [fixture.adapter]
        let remote = RefPackTestHub()
        await #expect(throws: StudioError.self) {
            try await session.stageLocalTakeFiles(
                take, directory: root, pins: [:], hub: RenderHub(token: "read", transport: remote),
                account: session.gpu.runpodKeyFingerprint
            )
        }
        try Data([0]).write(to: root.appendingPathComponent(fixture.adapter.retainedPath))
        #expect(throws: StudioError.self) { try take.privateTakeFiles(in: root, pins: [:]) }
        #expect(session.pendingPrompt == nil && remote.uploads == 0)
    }

    @Test func mismatchedOrMissingPrivatePinsCannotReplaceReviewedInputs() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try shot(in: root)
        let wrong = RenderHubFile(url: "https://example.invalid", sha256: String(repeating: "0", count: 64), bytes: 1)
        var take = fixture.take
        #expect(throws: StudioError.self) {
            try take.prepareHubTake(files: [:], directory: root, transfers: [fixture.guide.digest: wrong])
        }
        #expect(throws: StudioError.self) { try take.prepareHubTake(files: [:], directory: root) }
        take.inputs = [fixture.adapter]
        #expect(throws: StudioError.self) { try take.prepareHubTake(files: [:], directory: root) }
        #expect(throws: StudioError.self) {
            try take.prepareHubTake(files: [fixture.adapter.digest: wrong], directory: root)
        }
    }
}
