@testable import ConceptStudio
import Foundation
import Testing

/// A Compute job is marked done only after its outputs are recorded in their project, and recording the same
/// collection again keeps the outputs it already recorded.
@MainActor struct ComputeCollectionOrderTests {
    private struct RecordFailed: Error {}

    @Test func aFailedProjectRecordLeavesTheReferenceJobCollecting() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        _ = try await connectComputePod(to: session)
        let workspace = session.gpu
        let guardAgent = try #require(workspace.agent)
        session.project = try await makeDemoProject()
        let project = try #require(session.project)
        defer { session.stopImageAnalysis(); try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let artifact = Data("refpack".utf8)
        let receipt = ConceptStudio.ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefpack: 289, visualTokensRefmod: 0, audioTokens: 0,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/violet.safetensors",
                format: "bexplains.refpack", target: "h3", entryCount: 1, entryKinds: [.image],
                tokens: 289, sizeBytes: artifact.count, sha256: sha256(artifact)
            )],
            createdAt: "2026-12-05T21:00:00Z"
        )
        let agent = try FakeReferenceAssetAgent(
            outputs: ["receipt.json": JSONEncoder().encode(receipt), "refpack/violet.safetensors": artifact],
            logText: "[refasset] complete violet"
        )
        await agent.useGuard(guardAgent)
        workspace.agent = agent
        workspace.updateServiceState([AgentService(
            name: "build-reference-asset", state: "idle", groupAlive: false, available: true, supportsHFToken: true
        )])
        let request = ReferenceAssetBuildRequest(
            slug: "violet", name: "VIOLET", trigger: "VIOLET",
            config: ConceptReferenceConfig(role: .character, selectedMediaNames: [image.id]),
            visualInputs: [ReferenceAssetBuildInput(sampleID: image.id, fileURL: image.url, kind: .image)],
            audioInput: nil
        )

        await #expect(throws: RecordFailed.self) {
            try await workspace.buildReferenceAsset(
                request, in: project.directory, record: { _ in throw RecordFailed() }, progress: { _ in }
            )
        }
        #expect(session.compute.jobs.records.last?.state == .collecting)
    }

    @Test func recordingTheSameUpscaleAgainKeepsItsFile() throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        let origin = temporaryTestDirectory("upscale-record")
        defer { try? FileManager.default.removeItem(at: origin) }
        let runFolder = ProjectAppState.folder(in: origin).appendingPathComponent("upscaled/run-1")
        try FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)
        let result = runFolder.appendingPathComponent("first.png")
        try Data("upscaled".utf8).write(to: result)
        let outcome = UpscaleOutcome(results: ["first.webp": result])
        let target = UpscaleTarget(shortSide: 768)

        try session.recordUpscale(outcome, in: origin, runFolder: runFolder, model: .large, target: target)
        try session.recordUpscale(outcome, in: origin, runFolder: runFolder, model: .large, target: target)
        #expect(FileManager.default.fileExists(atPath: result.path))
        #expect(ProjectMediaState.load(in: origin).pendingUpscales.map(\.resultPath) == ["upscaled/run-1/first.png"])

        let newer = ProjectAppState.folder(in: origin).appendingPathComponent("upscaled/run-2")
        try FileManager.default.createDirectory(at: newer, withIntermediateDirectories: true)
        let replacement = newer.appendingPathComponent("first.png")
        try Data("again".utf8).write(to: replacement)
        try session.recordUpscale(
            UpscaleOutcome(results: ["first.webp": replacement]), in: origin, runFolder: newer, model: .large,
            target: target
        )
        #expect(!FileManager.default.fileExists(atPath: result.path))
    }
}
