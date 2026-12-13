import ConceptCore
@testable import ConceptStudio
import Foundation
import ImageIO
import Testing

@Suite("Checkpoint sample grid")
struct SampleGridTests {
    /// What the cloud GPU answers for a run that lost one picture at step 500, whose step-500
    /// checkpoint the trainer has already removed, and whose step-250 checkpoint is kept.
    private static let reply = Data("""
    {"run_id": "source", "prompts": ["a", "b", "c", "d"], "seed": 42, "sample_every": 250, "rows": [
      {"step": 0, "base": true, "checkpoint": null, "kept": false, "cells": [
        {"prompt": 0, "path": "s/0_0.jpg"}, {"prompt": 1, "path": "s/0_1.jpg"},
        {"prompt": 2, "path": "s/0_2.jpg"}, {"prompt": 3, "path": "s/0_3.jpg"}]},
      {"step": 250, "base": false, "checkpoint": "source/source_000000250.safetensors", "kept": true, "cells": [
        {"prompt": 0, "path": "s/250_0.jpg"}, {"prompt": 1, "path": "s/250_1.jpg"},
        {"prompt": 2, "path": "s/250_2.jpg"}, {"prompt": 3, "path": "s/250_3.jpg"}]},
      {"step": 500, "base": false, "checkpoint": null, "kept": false, "cells": [
        {"prompt": 0, "path": "s/500_0.jpg"}, {"prompt": 1, "path": "s/500_1.jpg"},
        {"prompt": 2, "path": null}, {"prompt": 3, "path": "s/500_3.jpg"}]}]}
    """.utf8)

    @MainActor private func monitoring(_ agent: HistoryAgent, _ preferences: UserDefaults) -> GPUWorkspace {
        let workspace = makeWorkspace(GPUTransport(), preferences)
        let pod = RentedPod(id: "offline", status: "RUNNING", cost: 1, gpu: .init(count: 1))
        workspace.pod = pod
        workspace.saved = SavedPod(
            pod: pod, started: Date(), hourlyRate: 1, budget: 10, trainer: "aitoolkit",
            runID: "source", volumeID: "pod:offline"
        )
        workspace.runID = "source"
        workspace.trainingState = "running"
        workspace.result = TrainingResult(
            runID: "source", outputRepo: "", destination: .download, volumeID: "pod:offline", state: .training
        )
        workspace.agent = agent
        return workspace
    }

    @MainActor @Test
    func aReconnectShowsTheSameRowsAndAMissingPictureStaysAHole() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let grid = try JSONDecoder().decode(SampleGrid.self, from: Self.reply)
        let agent = HistoryAgent()
        let pictures = grid.rows.flatMap(\.cells).compactMap(\.path)
        await agent.serve(Dictionary(uniqueKeysWithValues: pictures.map { ($0, Data($0.utf8)) }))
        await agent.show(grid)

        let first = monitoring(agent, preferences)
        await first.refreshSampleGrid()
        // A second app session knows nothing but the run: it reads the same grid back.
        let second = monitoring(agent, preferences)
        await second.refreshSampleGrid()

        for workspace in [first, second] {
            let shown = try #require(workspace.sampleGrid)
            #expect(shown == grid)
            #expect(shown.rows.map(\.title) == ["Before training", "Step 250", "Step 500"])
            #expect(shown.missingPictures == 1)
            #expect(shown.rows[2].cells[2].path == nil)
            // Every picture the grid names is on the Mac with the bytes of exactly that cell.
            #expect(Set(workspace.samplePictures.keys) == Set(pictures))
            for (path, file) in workspace.samplePictures {
                #expect(try Data(contentsOf: file) == Data(path.utf8))
            }
        }
    }

    @MainActor @Test
    func movieSamplesShareTheFirstFrameWithTheCriticAndKeepAnUnreadableCellSeparate() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let good = "samples/step_000200_1.mp4", damaged = "samples/step_000200_0.mp4"
        let row = SampleGrid.Row(
            step: 200, base: false, checkpoint: "step_000200.safetensors", kept: false,
            cells: [.init(prompt: 0, path: damaged), .init(prompt: 1, path: good)]
        )
        let agent = HistoryAgent()
        await agent.show(SampleGrid(
            runID: "source", prompts: ["a", "b"], seed: 42, sampleEvery: 200, rows: [row]
        ))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try ProductionMovieFixture.copy(frames: 20, to: file)
        let bytes = try Data(contentsOf: file)
        await agent.serve([damaged: Data("corrupt".utf8), good: bytes])
        let workspace = monitoring(agent, preferences)
        await workspace.refreshSampleGrid()
        #expect(workspace.unavailableSamples == [damaged])
        #expect(workspace.samplePictures[damaged] == nil)
        let frame = try #require(workspace.samplePictures[good])
        let source = try #require(CGImageSourceCreateWithURL(frame as CFURL, nil))
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil) != nil)
        let first = try await MediaEditor.frame(url: file, seconds: 0)
        #expect(try Data(contentsOf: frame) == MediaEditor.png(first.image))

        await agent.serve([damaged: bytes])
        await workspace.refreshSampleGrid()
        #expect(workspace.samplePictures[good] == frame)
        #expect(workspace.samplePictures[damaged] != nil && workspace.unavailableSamples.isEmpty)
    }

    @MainActor @Test
    func theCloudGPUIsNotStoppedUnlessTheCheckpointWasKept() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let grid = try JSONDecoder().decode(SampleGrid.self, from: Self.reply)
        let agent = HistoryAgent()
        await agent.show(grid, refusingKeep: true)
        let workspace = monitoring(agent, preferences)
        await workspace.refreshSampleGrid()

        let confirmed = try #require(workspace.sampleStopTarget)
        await workspace.keepAndStop(grid.rows[1], confirmed: confirmed)
        #expect(workspace.pod?.status == "RUNNING" && !workspace.isStopping)
        #expect(workspace.message.contains("not stopped and is still billing"))
        #expect(await agent.keptCheckpoints.isEmpty)

        // A row whose checkpoint the trainer already removed cannot be kept, and says so.
        await workspace.keepAndStop(grid.rows[2], confirmed: confirmed)
        #expect(workspace.message.contains("no saved checkpoint to keep"))
        #expect(workspace.pod?.status == "RUNNING")

        await agent.show(grid)
        #expect(await workspace.keepCheckpoint(grid.rows[1]))
        #expect(await agent.keptCheckpoints == ["source/source_000000250.safetensors"])

        // A finished output on this cloud GPU is not saved yet: the checkpoint is kept, the GPU is
        // not stopped, and the message says it is still billing and why.
        workspace.generation = GeneratedComparison(
            runID: "comparison", sourceRunID: "source", checkpoint: "chosen.safetensors", trainer: "aitoolkit",
            volumeID: "pod:offline", startedAt: Date(), state: .pending, paramsJSON: Data("{}".utf8)
        )
        #expect(workspace.resultNeedsSaving)
        await workspace.keepAndStop(grid.rows[1], confirmed: confirmed)
        #expect(workspace.pod?.status == "RUNNING" && !workspace.isStopping)
        #expect(workspace.message.contains("is kept") && workspace.message.contains("still billing"))
    }

    @MainActor @Test
    func anotherRunNeverShowsThisRunsPicturesOrKeepsItsCheckpoints() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let grid = try JSONDecoder().decode(SampleGrid.self, from: Self.reply)
        let agent = HistoryAgent()
        let pictures = grid.rows.flatMap(\.cells).compactMap(\.path)
        await agent.serve(Dictionary(uniqueKeysWithValues: pictures.map { ($0, Data($0.utf8)) }))
        await agent.show(grid)
        let workspace = monitoring(agent, preferences)

        // Refresh pressed while the automatic refresh is still downloading: both finish whole.
        async let first: Void = workspace.refreshSampleGrid()
        async let second: Void = workspace.refreshSampleGrid()
        _ = await (first, second)
        #expect(workspace.sampleGridNote.isEmpty && Set(workspace.samplePictures.keys) == Set(pictures))
        for (path, file) in workspace.samplePictures {
            #expect(try Data(contentsOf: file) == Data(path.utf8))
        }

        // The user turns to another run whose grid this cloud GPU cannot give.
        workspace.runID = "other"
        await agent.withholdGrid()
        await workspace.refreshSampleGrid()
        #expect(workspace.sampleGrid == nil && workspace.samplePictures.isEmpty)
        #expect(!workspace.sampleGridNote.isEmpty)
        // A row left over from the first run cannot be kept under the second.
        #expect(await workspace.keepCheckpoint(grid.rows[1]) == false)
        #expect(await agent.keptCheckpoints.isEmpty)
    }

    @MainActor @Test func sampleQuoteCountsPicturesWithoutGuessingTheTime() throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = makeWorkspace(UnreachableAgentTransport(), preferences)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.samplesEnabled = true
        workspace.steps = 1000
        workspace.checkpointEvery = 300
        #expect(workspace.sampleOverhead.contains("Adds 20 pictures"))
        #expect(workspace.sampleOverhead.contains("No time estimate"))
        workspace.checkpointEvery = 0
        #expect(!workspace.sampleOverhead.contains("before training"))
    }

    @MainActor @Test func fittingQuoteUsesTheSelectedCardThenOnlyTheRunningCard() throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = makeWorkspace(UnreachableAgentTransport(), preferences)
        workspace.projectFolder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        workspace.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        workspace.samplesEnabled = true
        workspace.hubToken = "fixture"
        let card = "NVIDIA RTX PRO 6000 Blackwell Server Edition"
        let offer = GPUOffer(
            gpuID: card, name: card, memory: 96, price: 2.69, maxCount: 2,
            dataCenters: [.init(id: "studio", availability: "HIGH")]
        )
        workspace.offers = [offer]
        workspace.selectedGPU = offer.id
        #expect(workspace.sampleOverhead.contains("No time estimate"))
        workspace.fittingDigest = "synthetic"
        #expect(workspace.sampleOverhead.contains("Adds 44 pictures"))
        #expect(workspace.sampleOverhead.contains(StudioMoney.format(0.18)))
        workspace.gpuCount = 2
        #expect(workspace.sampleOverhead.contains("No time estimate"))
        workspace.gpuCount = 1
        workspace.pod = .init(id: "active", status: "RUNNING", cost: 3.60, gpu: .init(count: 1))
        #expect(workspace.sampleOverhead.contains("No time estimate"))
        workspace.pod = .init(id: "active", status: "RUNNING", cost: 3.60, gpu: .init(count: 1, id: card))
        workspace.steps = 1000
        #expect(workspace.sampleOverhead.contains(StudioMoney.format(0.12))) // Baseline and four rows.
        workspace.repeatSourceRunID = "custom"
        #expect(workspace.sampleOverhead.contains("No time estimate"))
        workspace.repeatSourceRunID = ""
        workspace.trainingResolutions = [512]
        #expect(workspace.sampleOverhead.contains("No time estimate"))
    }

    @Test func samplesIncludeTheFinalToolkitRowBetweenIntervals() {
        #expect(SampleGridPlan.pictures(steps: 1000, every: 300, trainer: "aitoolkit") == 20)
        #expect(SampleGridPlan.pictures(steps: 1000, every: 250, trainer: "aitoolkit") == 20)
        #expect(SampleGridPlan.pictures(steps: 1000, every: 300, trainer: "ltx") == 16)
        #expect(SampleGridPlan.pictures(steps: 1000, every: 0, trainer: "aitoolkit") == 0)
    }

    @MainActor @Test func keepingHistoryCannotStopTheRunOnTheSameVolume() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let grid = try JSONDecoder().decode(SampleGrid.self, from: Self.reply)
        let agent = HistoryAgent()
        await agent.show(grid)
        let workspace = monitoring(agent, preferences)
        await workspace.refreshSampleGrid()
        let confirmed = try #require(workspace.sampleStopTarget)
        workspace.runHistory = [TrainingRun(
            runID: "source", trainer: "aitoolkit", datasetRepo: "org/synthetic", datasetContainsVideo: false,
            paramsJSON: Data("{}".utf8), volumeID: "pod:offline", startedAt: Date(), updatedAt: Date(),
            podSpendAtStart: 0
        )]
        workspace.selectedHistoryRunID = "source"
        workspace.runID = "live"
        workspace.result = TrainingResult(
            runID: "live", outputRepo: "", destination: .download, volumeID: "pod:offline", state: .training
        )
        #expect(workspace.monitoredRunID == "source")
        #expect(workspace.sampleStopTarget == nil)
        await workspace.keepAndStop(grid.rows[1], confirmed: confirmed)
        #expect(await agent.keptCheckpoints.isEmpty)
        #expect(await workspace.keepCheckpoint(grid.rows[1]))
        #expect(workspace.pod?.status == "RUNNING")
    }

    @MainActor @Test(arguments: ["pod", "volume", "agent", "run"])
    func changingTheRentalWhileKeepingDoesNotStopItsReplacement(change: String) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let grid = try JSONDecoder().decode(SampleGrid.self, from: Self.reply)
        let agent = HistoryAgent()
        await agent.show(grid)
        let workspace = monitoring(agent, preferences)
        await workspace.refreshSampleGrid()
        let confirmed = try #require(workspace.sampleStopTarget)
        await agent.pauseKeep()
        let pending = Task { await workspace.keepAndStop(grid.rows[1], confirmed: confirmed) }
        await agent.waitForKeep()
        switch change {
        case "pod":
            workspace.pod = RentedPod(id: "replacement", status: "RUNNING", cost: 1, gpu: .init(count: 1))
        case "agent": workspace.agentStartRevision += 1
        case "volume": workspace.saved?.volumeID = "replacement"
        default: workspace.runID = "replacement"
        }
        await agent.releaseKeep()
        await pending.value
        #expect(workspace.message.contains("No stop was sent"))
        #expect(workspace.pod?.status == "RUNNING")
        #expect(!workspace.isStopping)
    }

    @MainActor @Test
    func aModelThatCannotDrawSamplesIsNeverAskedTo() throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = makeWorkspace(GPUTransport(), preferences)
        workspace.samplesEnabled = true
        let facts = (profile: "plain", triggers: "NORA7", video: false)
        let able = try #require(ModelTable.shared.models.first { $0.preview.trainingSamples })
        let unable = try #require(ModelTable.shared.models.first { !$0.preview.trainingSamples })

        workspace.trainer = able.trainer
        workspace.baseModel = able.modelRef
        let asked = workspace.trainingParams(dataset: "d", inputFacts: facts, items: 20)
        #expect(asked["sample_prompts"]?.arrayValue?.count == SampleGridPlan.columns.count)
        #expect(asked["sample_every"] == asked["save_every"])

        workspace.trainer = unable.trainer
        workspace.baseModel = unable.modelRef
        #expect(!workspace.samplesSupported)
        let spared = workspace.trainingParams(dataset: "d", inputFacts: facts, items: 20)
        #expect(spared["sample_every"]?.intValue == 0 && spared["sample_prompts"] == nil)
    }
}
