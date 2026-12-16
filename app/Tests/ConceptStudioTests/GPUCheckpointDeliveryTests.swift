@testable import ConceptStudio
import Foundation
import Testing

@MainActor @Suite("GPU checkpoint and final LoRA delivery")
struct GPUCheckpointDeliveryTests {
    @Test(arguments: [true as Bool?, nil])
    func failedHubPushSavesTheFinalModelAndKeepsCheckpointPublicationPending(hasPendingCheckpoints: Bool?)
        async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let project = temporaryTestDirectory("gpu-pending-checkpoints")
        defer { try? FileManager.default.removeItem(at: project) }
        let transport = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        await transport.failPush(true)
        let weights = Data("verified final LoRA".utf8)
        let downloader = FakeDownloader(["final.safetensors": weights])
        let workspace = makeWorkspace(transport, preferences, downloader: downloader)
        try workspace.configure(runpodKey: "provider-only", hubToken: "hub-write", imageName: "test")
        workspace.projectFolder = project
        await workspace.refreshOffers()
        workspace.useSavedStorage()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value

        _ = try await captionedUploadProject(at: project)
        await workspace.train(datasetRepo: "test/images", output: HubDestination(repo: "me/lora"))
        let started = try #require(workspace.result)
        try #require(started.destination == .hub)
        let runID = started.runID
        let final = "trained/final.safetensors"
        await transport.files([
            RunFile(path: "trained/final_000000100.safetensors", size: 3, sha256: sha256(Data("old".utf8))),
            RunFile(path: final, size: weights.count, sha256: sha256(weights)),
        ], hasPendingCheckpoints: hasPendingCheckpoints)
        // The trainer wrapper returns the final publisher's exit code.
        await transport.finish("trainer-aitoolkit", state: "failed")
        await workspace.refresh()
        await workspace.retrievalTask?.value

        let folder = try workspace.resultsFolder(for: runID)
        #expect(try Data(contentsOf: folder.appendingPathComponent(final)) == weights)
        #expect(workspace.result?.state == .pending)
        #expect(workspace.resultNeedsSaving)
        let expectedStatus = hasPendingCheckpoints == true
            ? "Checkpoint uploads to me/lora are still pending."
            : "The checkpoint upload status could not be checked."
        #expect(workspace.message.contains(expectedStatus))
        let record = ProjectTrainingRecord.load(from: project)
        #expect(record.results.last?.savedFolder == folder.path)
        #expect(record.runs.last?.localSavedFolder == folder.path)
        let pending = try #require(preferences.data(forKey: GPUWorkspace.pendingResultKey))
        #expect(try JSONDecoder().decode(TrainingResult.self, from: pending) == workspace.result)
        let paths = await downloader.requests.map { $0.url?.path() }
        #expect(paths == ["/runs/\(runID)/files/\(final)"])
        #expect(await transport.starts.filter { $0.url?.path() == "/services/push-lora/start" }.count == 1)

        await workspace.retrieveResult()
        #expect(await downloader.requests.count == 1)
        #expect(workspace.result?.state == .pending)
        try Data("corrupted local copy".utf8).write(to: folder.appendingPathComponent(final))
        await workspace.retrieveResult()
        #expect(await downloader.requests.count == 2)
        #expect(try Data(contentsOf: folder.appendingPathComponent(final)) == weights)
        await workspace.stopEverything()
        #expect(await transport.stopCalls == 0)
        #expect(workspace.message.contains("Checkpoint uploads are still pending"))
        await transport.failPush(false)
        await workspace.retrieveResult()
        #expect(workspace.result?.state == .pushed(repo: "me/lora"))
        #expect(workspace.result?.savedFolder == folder.path)
        #expect(preferences.data(forKey: GPUWorkspace.pendingResultKey) == nil)
        await workspace.stopEverything()
    }

    @Test func completedMacCopyDoesNotReleasePendingCheckpointCustodyOnAPodDisk() {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let workspace = makeWorkspace(GPUTransport(), preferences.defaults)
        workspace.pod = RentedPod(id: "fixture", status: "EXITED", cost: 1, gpu: .init(count: 1))
        let result = TrainingResult(
            runID: "saved-run", outputRepo: "fixture/model", destination: .hub, volumeID: "pod:fixture",
            state: .pending, localFolder: "/tmp/fixture/saved-run"
        )
        let historical = TrainingRun(
            runID: result.runID, trainer: "aitoolkit", datasetRepo: "fixture/data", datasetContainsVideo: false,
            paramsJSON: Data("{}".utf8), volumeID: result.volumeID, startedAt: Date(), updatedAt: Date(),
            result: result, podSpendAtStart: 0
        )
        workspace.runHistory = [historical]

        #expect(workspace.undeliveredPodOutputs == ["training run saved-run"])
        workspace.runHistory[0].result?.state = .pushed(repo: "fixture/model")
        #expect(workspace.undeliveredPodOutputs.isEmpty)
    }
}
