@testable import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

struct ReferenceAssetSlugAndBudgetTests {
    @Test func conceptSlugsAvoidReservedFoldersAndRefuseCollisions() throws {
        let hero = try Concept(trigger: "Hero", targetConcept: .facialIdentity)
        let lowerHero = try Concept(trigger: "hero", targetConcept: .facialIdentity)
        let villain = try Concept(trigger: "VILLAIN", targetConcept: .facialIdentity)
        #expect(try ReferenceAssetSlug.forConcept("VILLAIN", among: [hero, villain]) == "villain")
        #expect(throws: StudioError.self) {
            try ReferenceAssetSlug.forConcept("Hero", among: [hero, lowerHero, villain])
        }
        #expect(ReferenceAssetSlug.forConcept("AUDIO") == "audio-ref")
        #expect(ReferenceAssetSlug.forConcept("Bundles") == "bundles-ref")
        #expect(ReferenceAssetSlug.forConcept("audio.references.references") == "audio-ref")
        let longStem = String(repeating: "a", count: 53)
        #expect(ReferenceAssetSlug.forConcept(longStem + ".references-extra") == longStem)
    }

    @Test func refModAudioBudgetUsesTheEncodersThirtySecondCap() {
        // RefMod audio is truncated to 30 s by the encoder; RefPack keeps the whole clip.
        let longVoice = ReferenceTokenCalculator.budgetSummary(estimates: [], audioDurationSeconds: 65)
        #expect(longVoice.refModTotalTokens == 2400 && longVoice.refPackTotalTokens == 5200)
        #expect(!longVoice.exceedsRefModCeiling && !longVoice.exceedsH3Ceiling)
    }

    @Test func builtFormatsUseTheirOwnArtifactCounts() {
        let receipt = ReferenceAssetReceipt(
            slug: "voice", name: "Voice", role: .audio, conceptType: "voice", audioTokens: 5200,
            artifacts: [
                ReferenceAssetArtifact(kind: "refpack_audio", path: "voice.audio.safetensors", tokens: 5200),
                ReferenceAssetArtifact(kind: "refmod", path: "voice.safetensors", entryKinds: [.audio], tokens: 2400),
            ]
        )
        let built = BuiltReferenceAsset(
            buildID: "build", slug: "voice", trigger: "Voice", relativeDirectory: "build", receipt: receipt,
            createdAt: Date()
        )
        #expect(built.totalRefPackTokens == 5200)
        #expect(built.totalRefModTokens == 2400)
    }

    /// A missing or truncated artifact must never publish a build, even if its transfer checksum is correct.
    @MainActor @Test(arguments: [nil, Data("ref".utf8), Data("wrong!!".utf8)] as [Data?])
    func anIncompleteDownloadNeverReplacesTheCompleteBuild(artifact: Data?) async throws {
        let session = makeTestSession()
        session.project = try await makeDemoProject()
        let project = try #require(session.project)
        defer { session.stopImageAnalysis(); try? FileManager.default.removeItem(at: project.directory) }
        let image = try #require(project.images.first)
        let receipt = ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefpack: 289, visualTokensRefmod: 1024,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/violet.safetensors",
                format: "bexplains.refpack", target: "h3", entryCount: 1, entryKinds: [.image],
                tokens: 289, sizeBytes: 7, sha256: sha256(Data("refpack".utf8))
            )],
            createdAt: "2026-12-01T10:00:00Z"
        )
        var outputs = try ["receipt.json": JSONEncoder().encode(receipt)]
        outputs["refpack/violet.safetensors"] = artifact
        let agent = FakeReferenceAssetAgent(outputs: outputs, logText: "[refasset] complete violet")
        let workspace = session.gpu
        workspace.pod = RentedPod(id: "pod-1", status: "RUNNING", cost: 0.89, gpu: .init(count: 1))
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
        await #expect(throws: StudioError.self) {
            _ = try await workspace.buildReferenceAsset(request, in: project.directory) { _ in }
        }
        let slugFolder = ReferenceAssetPaths.rootFolder(in: project.directory).appendingPathComponent("violet")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: slugFolder.path)) ?? []
        #expect(left.isEmpty)
    }
}
