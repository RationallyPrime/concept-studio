import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("Warm training pod checkpoint comparison")
struct WarmCheckpointComparisonTests {
    private struct FixtureEnv {
        let workspace: GPUWorkspace
        let agent: HistoryAgent
        let row: SampleGrid.Row
        let project: URL
        let cleanup: () -> Void
    }

    private static func writeLocalCheckpoint(at relativePath: String, in folder: URL) throws {
        let fileURL = folder.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("synthetic-mac-lora".utf8).write(to: fileURL)
        let config = "{\"config\":{\"process\":[{\"model\":{},\"network\":{\"type\":\"lora\"},\"train\":{}}]}}"
        try Data(config.utf8).write(to: folder.appendingPathComponent("native-config.json"))
    }

    @MainActor
    private func makeFixture(
        baseModel: String = "black-forest-labs/FLUX.1-dev",
        trainer: String = "aitoolkit",
        volumeID: String = "pod:warm-1",
        checkpointPath: String = "_kept/run-warm_000000500.safetensors",
        publishedRepo: String? = nil,
        serveOnPod: Bool = true,
        saveLocally: Bool = false,
        trainingActive: Bool = false,
        gpuMemoryMiB: Int = 81920
    ) async throws -> FixtureEnv {
        let (preferences, suite) = try temporaryPreferences()
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)

        let workspace = makeWorkspace(GPUTransport(), preferences)
        let agent = HistoryAgent()
        let pod = RentedPod(id: "warm-1", status: "RUNNING", cost: 1.5, gpu: .init(count: 1))
        workspace.projectFolder = project
        workspace.pod = pod
        workspace.saved = SavedPod(
            pod: pod, started: Date(), hourlyRate: 1.5, budget: 10,
            trainer: trainer, runID: "run-warm", volumeID: volumeID
        )
        workspace.runID = "run-warm"
        workspace.trainingState = trainingActive ? "running" : "exited"
        workspace.hubToken = "" // No Hub account / no compulsory upload.
        await agent.setGPUMemoryMiB(gpuMemoryMiB)
        workspace.agent = agent
        await workspace.updateServiceState(agent.services())

        let resultState: TrainingResult.State = if trainingActive {
            .training
        } else if let repo = publishedRepo {
            .pushed(repo: repo)
        } else {
            try .saved(folder: workspace.resultsFolder(for: "run-warm").path)
        }
        var run = TrainingRun(
            runID: "run-warm", trainer: trainer, datasetRepo: "", datasetContainsVideo: false,
            localInputDigest: "digest-local",
            paramsJSON: JSONValue.object([
                "run_id": .string("run-warm"),
                "base_model": .string(baseModel),
                "resolution": .int(1024),
                "rank": .int(16),
            ]).pythonDumpsData(),
            volumeID: volumeID, startedAt: Date(), updatedAt: Date(),
            result: TrainingResult(
                runID: "run-warm", outputRepo: publishedRepo ?? "",
                destination: publishedRepo == nil ? .download : .hub,
                volumeID: volumeID, state: resultState
            ),
            podSpendAtStart: 0
        )

        var podFiles: [String: Data] = ["samples/500_0.png": Data("sample".utf8)]
        if serveOnPod { podFiles[checkpointPath] = Data("synthetic-warm-lora".utf8) }
        await agent.serve(podFiles)

        if saveLocally {
            let folder = try workspace.resultsFolder(for: "run-warm")
            try Self.writeLocalCheckpoint(at: checkpointPath, in: folder)
            run.localFolder = folder.path
        }

        workspace.runHistory = [run]
        workspace.selectedHistoryRunID = run.runID
        workspace.result = run.result

        let row = SampleGrid.Row(
            step: 500, base: false, checkpoint: checkpointPath,
            kept: checkpointPath.hasPrefix("_kept/"),
            cells: [.init(prompt: 0, path: "samples/500_0.png")]
        )
        let grid = SampleGrid(
            runID: "run-warm", prompts: ["NORA7 portrait in daylight"], seed: 77,
            sampleEvery: 250, rows: [
                .init(step: 0, base: true, checkpoint: nil, kept: false, cells: [.init(prompt: 0, path: nil)]),
                row,
            ]
        )
        await agent.show(grid)
        await workspace.refreshSampleGrid()

        return FixtureEnv(
            workspace: workspace, agent: agent, row: row, project: project,
            cleanup: {
                preferences.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: project)
            }
        )
    }

    @MainActor @Test
    func keptCheckpointComparesDirectlyOnWarmPodWithoutHubOrSecondRental() async throws {
        let env = try await makeFixture(serveOnPod: true, saveLocally: false)
        defer { env.cleanup() }

        let status = env.workspace.warmCheckpointComparisonStatus(for: env.row)
        #expect(status == .ready(
            runID: "run-warm",
            checkpointPath: "_kept/run-warm_000000500.safetensors",
            defaultPrompt: "NORA7 portrait in daylight",
            defaultSeed: 77
        ))

        try await env.workspace.startWarmCheckpointComparison(
            row: env.row,
            prompts: ["NORA7 portrait in daylight", "NORA7 medium shot in kitchen"],
            seeds: [77, 88],
            inferenceSteps: 28,
            videoFrames: 1
        )

        let start = try #require(await env.agent.starts.last)
        #expect(start.service == "generate-aitoolkit")
        #expect(start.params["source_run_id"]?.stringValue == "run-warm")
        #expect(start.params["checkpoint"]?.stringValue == "_kept/run-warm_000000500.safetensors")
        #expect(start.params["source"] == nil) // Reuses checkpoint on warm pod: zero upload, zero Hub.
        #expect(start.params["hf_token"] == nil)
        #expect(await env.agent.uploads.isEmpty)
        #expect(env.workspace.pod?.id == "warm-1")
        #expect(env.workspace.generation?.volumeID == "pod:warm-1")
        #expect(env.workspace.activeWarmComparison(for: env.row)?.runID == env.workspace.generation?.runID)
    }

    @MainActor @Test
    func h3VideoKeptCheckpointComparesWithRealFrameCountOnWarmPod() async throws {
        // MiniMax H3 video requires a 96 GB GPU and uses the 4n+1 / 5+17k frame law (default 39 frames @ 24 fps).
        let env = try await makeFixture(
            baseModel: GPUWorkspace.h3BaseModel, serveOnPod: true, saveLocally: false, gpuMemoryMiB: 98304
        )
        defer { env.cleanup() }

        let run = try #require(env.workspace.monitoredRun)
        #expect(run.supportsGeneration(in: env.workspace.modelTable))
        #expect(run.generatesVideo(in: env.workspace.modelTable))
        #expect(run.defaultGenerationFrames(in: env.workspace.modelTable) == 39)

        // Reject invalid H3 frame count before dispatching to the pod.
        await #expect(throws: Error.self) {
            try await env.workspace.startWarmCheckpointComparison(
                row: env.row, prompts: ["NORA7 walks into frame"], seeds: [42], videoFrames: 12
            )
        }
        #expect(await env.agent.starts.isEmpty)

        // Real 39-frame MiniMax H3 video comparison runs directly on the warm pod without Hub upload.
        try await env.workspace.startWarmCheckpointComparison(
            row: env.row, prompts: ["NORA7 walks into frame"], seeds: [42], videoFrames: 39
        )
        let start = try #require(await env.agent.starts.last)
        #expect(start.service == "generate-aitoolkit")
        #expect(start.params["source_run_id"]?.stringValue == "run-warm")
        #expect(start.params["checkpoint"]?.stringValue == "_kept/run-warm_000000500.safetensors")
        #expect(start.params["num_frames"]?.intValue == 39)
        #expect(start.params["frame_rate"]?.doubleValue == 24.0)
        #expect(start.params["inference_steps"]?.intValue == 28)
        #expect(start.params["guidance_scale"]?.doubleValue == 1.0)
        #expect(start.params["source"] == nil)
        #expect(start.params["hf_token"] == nil)
        #expect(await env.agent.uploads.isEmpty)

        // Under-sized 80 GB pod is refused before starting H3 generation.
        let smallPodEnv = try await makeFixture(
            baseModel: GPUWorkspace.h3BaseModel, serveOnPod: true, saveLocally: false, gpuMemoryMiB: 81920
        )
        defer { smallPodEnv.cleanup() }
        await #expect(throws: Error.self) {
            try await smallPodEnv.workspace.startWarmCheckpointComparison(
                row: smallPodEnv.row, prompts: ["NORA7 walks into frame"], seeds: [42], videoFrames: 39
            )
        }
        #expect(await smallPodEnv.agent.starts.isEmpty)
    }

    @MainActor @Test
    func prunedPodCheckpointUsesLocalMacCopyAndRefusesHubFallback() async throws {
        // Local Mac copy works without Hub when pod copy was pruned.
        let localEnv = try await makeFixture(
            publishedRepo: "me/published-should-not-be-used", serveOnPod: false, saveLocally: true
        )
        defer { localEnv.cleanup() }

        try await localEnv.workspace.startWarmCheckpointComparison(
            row: localEnv.row, prompts: ["NORA7 portrait"], seeds: [42], videoFrames: 1
        )
        let localStart = try #require(await localEnv.agent.starts.last)
        let localSource = try #require(localStart.params["source"]?.objectValue)
        #expect(localSource["upload"]?.stringValue != nil)
        #expect(localSource["repo"] == nil)
        #expect(await localEnv.agent.uploads["comparison-lora.safetensors"] == Data("synthetic-mac-lora".utf8))

        // Neither on warm pod nor on Mac: refuses even if a published Hub repo exists.
        let hubOnlyEnv = try await makeFixture(
            publishedRepo: "me/published-only", serveOnPod: false, saveLocally: false
        )
        defer { hubOnlyEnv.cleanup() }

        await #expect(throws: Error.self) {
            try await hubOnlyEnv.workspace.startWarmCheckpointComparison(
                row: hubOnlyEnv.row, prompts: ["NORA7 portrait"], seeds: [42], videoFrames: 1
            )
        }
        #expect(await hubOnlyEnv.agent.starts.isEmpty)
    }

    @MainActor @Test
    func enforcesSmallComparisonCapsAndStaleOrBusyGuards() async throws {
        let env = try await makeFixture()
        defer { env.cleanup() }

        // Exceeds 2-prompt cap.
        await #expect(throws: Error.self) {
            try await env.workspace.startWarmCheckpointComparison(
                row: env.row, prompts: ["NORA7 one", "NORA7 two", "NORA7 three"], seeds: [42], videoFrames: 1
            )
        }
        // Exceeds 2-seed cap.
        await #expect(throws: Error.self) {
            try await env.workspace.startWarmCheckpointComparison(
                row: env.row, prompts: ["NORA7 one"], seeds: [1, 2, 3], videoFrames: 1
            )
        }
        // Base row has no checkpoint to compare.
        let baseRow = try #require(env.workspace.sampleGrid?.rows.first)
        if case .unavailable = env.workspace.warmCheckpointComparisonStatus(for: baseRow) {} else {
            Issue.record("Expected base row comparison to be unavailable")
        }
        // Active training blocks warm comparison on the same GPU.
        env.workspace.trainingState = "running"
        if case let .unavailable(reason) = env.workspace.warmCheckpointComparisonStatus(for: env.row) {
            #expect(reason.contains("training"))
        } else {
            Issue.record("Expected active training to block warm comparison")
        }
        // Stale sample sheet after pod switch blocks comparison.
        env.workspace.trainingState = "exited"
        env.workspace.pod = RentedPod(id: "other-pod", status: "RUNNING", cost: 1, gpu: .init(count: 1))
        if case let .unavailable(reason) = env.workspace.warmCheckpointComparisonStatus(for: env.row) {
            #expect(reason.contains("not from the run on screen"))
        } else {
            Issue.record("Expected stale sample grid to block warm comparison")
        }
        #expect(await env.agent.starts.isEmpty)
    }

    @MainActor @Test
    func h3ImageStaysCheckedSeparatelyAndUnconnectedUntilLiveGPUProof() async throws {
        let env = try await makeFixture(baseModel: "Comfy-Org/MiniMax-H3-Image")
        defer { env.cleanup() }

        let run = try #require(env.workspace.monitoredRun)
        #expect(!run.supportsGeneration(in: env.workspace.modelTable))

        let status = env.workspace.warmCheckpointComparisonStatus(for: env.row)
        guard case let .unavailable(reason) = status else {
            Issue.record("Expected MiniMax H3 Image to remain unconnected for warm comparison")
            return
        }
        #expect(reason.contains("MiniMax H3 Image"))
        #expect(reason.contains("training adapter"))

        await #expect(throws: Error.self) {
            try await env.workspace.startWarmCheckpointComparison(
                row: env.row, prompts: ["NORA7 portrait"], seeds: [42]
            )
        }
        #expect(await env.agent.starts.isEmpty)
    }
}
