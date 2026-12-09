@testable import ConceptStudio
import Foundation
import Testing

/// A reference build is published with one rename before its Compute job is marked done. If the app quits, or
/// recording the build fails, in between, collecting the job again must reuse the published build.
@MainActor struct ReferenceBuildRecollectionTests {
    private let project = FileManager.default.temporaryDirectory
        .appendingPathComponent("refbuild-recollect-\(UUID().uuidString)", isDirectory: true)

    private func agent() throws -> FakeReferenceAssetAgent {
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
        return try FakeReferenceAssetAgent(
            outputs: ["receipt.json": JSONEncoder().encode(receipt), "refpack/violet.safetensors": artifact],
            logText: "[refasset] complete violet"
        )
    }

    private func collect(_ workspace: GPUWorkspace, _ agent: FakeReferenceAssetAgent) async throws
        -> ReferenceAssetBuildOutcome {
        try await workspace.downloadReferenceAssetOutputs(
            runID: "build-1", slug: "violet", projectDirectory: project, agent: agent
        ) { _ in }
    }

    @Test func collectingAgainReusesTheAlreadyPublishedBuild() async throws {
        defer { try? FileManager.default.removeItem(at: project) }
        let workspace = GPUWorkspace(demoMode: true)
        let agent = try agent()
        let first = try await collect(workspace, agent)
        let second = try await collect(workspace, agent)
        #expect(second.outputDirectory == first.outputDirectory)
        #expect(second.receipt.artifacts.map(\.path) == ["refpack/violet.safetensors"])
        let siblings = try FileManager.default.contentsOfDirectory(
            atPath: first.outputDirectory.deletingLastPathComponent().path
        )
        #expect(siblings == ["build-1"])
    }

    @Test func aPublishedBuildThatNoLongerMatchesIsNotOverwritten() async throws {
        defer { try? FileManager.default.removeItem(at: project) }
        let workspace = GPUWorkspace(demoMode: true)
        let agent = try agent()
        let first = try await collect(workspace, agent)
        let artifact = first.outputDirectory.appendingPathComponent("refpack/violet.safetensors")
        try Data("truncated".utf8).write(to: artifact)
        await #expect(throws: StudioError.self) { try await collect(workspace, agent) }
        #expect(try Data(contentsOf: artifact) == Data("truncated".utf8))
    }
}
