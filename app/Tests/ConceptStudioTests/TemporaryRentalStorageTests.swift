import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor @Suite("Temporary rental storage")
struct TemporaryRentalStorageTests {
    /// The smallest file that reads as a finished checkpoint: one byte tensor named by its step.
    static func checkpoint(_ step: Int) -> Data {
        let header = Data(#"{"step\#(step)":{"dtype":"U8","shape":[1],"data_offsets":[0,1]}}"#.utf8)
        return withUnsafeBytes(of: UInt64(header.count).littleEndian) { Data($0) } + header + Data([UInt8(step % 251)])
    }

    static func listed(_ path: String, _ data: Data, minute: Double) -> RunFile {
        RunFile(
            path: path, size: data.count, sha256: sha256(data),
            modifiedAt: Date(timeIntervalSince1970: 1_800_000_000 + minute * 60)
        )
    }

    struct Rental {
        let workspace: GPUWorkspace
        let transport: UnreachableAgentTransport
        let downloader: FakeDownloader
        let project: URL
        let runID: String

        var folder: URL {
            project.appendingPathComponent("results/\(runID)")
        }

        func saved(_ name: String) -> Data? {
            try? Data(contentsOf: folder.appendingPathComponent(name))
        }
    }

    /// Rents with the default storage and starts training. The monitor is off, so each test decides when to look.
    private func train(_ preferences: UserDefaults, hub: Bool = false) async throws -> Rental {
        let transport = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        let downloader = FakeDownloader([:])
        let workspace = makeWorkspace(transport, preferences, downloader: downloader)
        try workspace.configure(runpodKey: "fixture", hubToken: hub ? "hub-write" : "", imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        workspace.checkpointCheckInterval = 0
        workspace.checkpointFreeBytes = { _ in 2_000_000_000 }
        await workspace.refreshOffers()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        try #require(workspace.usesTemporaryStorage, Comment(rawValue: workspace.message))
        let project = try await captionedUploadProject(at: temporaryTestDirectory("temporary-storage"))
        workspace.projectFolder = project.directory
        await workspace.train(datasetRepo: "test/images", output: HubDestination(repo: hub ? "me/lora" : ""))
        let result = try #require(workspace.result, Comment(rawValue: workspace.message))
        try #require(result.state == .training)
        return Rental(
            workspace: workspace, transport: transport, downloader: downloader,
            project: project.directory, runID: result.runID
        )
    }

    @Test func aDefaultRentalTurnsOffTheTemplatesDisk() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = UnreachableAgentTransport()
        let workspace = makeWorkspace(transport, preferences)
        try workspace.configure(runpodKey: "fixture", hubToken: "", imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        await workspace.refreshOffers()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        let body = try #require(await transport.createBodies.first)
        #expect(body["templateId"]?.stringValue == "mfelia91ws")
        // Leaving `mounts` out would bring the template's own disk back.
        #expect(body["mounts"] == .object([:]))
        #expect(body["disk"] == .int(350))
        #expect(workspace.usesTemporaryStorage)
        let session = makeTestSession(preferences: preferences)
        session.gpu = workspace
        let quit = StudioPrompt(kind: .stopWork(session.runningWork(for: .quit)), reply: StudioPromptReply()).message
        #expect(quit.contains("stopping it deletes its files"))
        #expect(!quit.contains("disk remain"))

        await workspace.stopEverything()
        #expect(!workspace.hasRunningPod)
        let saved = try #require(workspace.saved)
        #expect(workspace.keptStorageCost(saved).contains("No storage charge"))
        #expect(!workspace.message.contains("storage charges continue"))
        await workspace.startStoppedComputer()
        #expect(!workspace.hasRunningPod)
        #expect(workspace.message.contains("Rent a new one"))
    }

    @Test func aChosenVolumeStillMountsAndKeepsItsFiles() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = UnreachableAgentTransport()
        let workspace = makeWorkspace(transport, preferences)
        try workspace.configure(runpodKey: "fixture", hubToken: "", imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        await workspace.refreshOffers()
        workspace.useSavedStorage()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        let body = try #require(await transport.createBodies.first)
        #expect(body["mounts"]?.objectValue?["network"] != nil)
        #expect(body["disk"] == .int(50))
        #expect(!workspace.usesTemporaryStorage)
        await workspace.stopEverything()
        #expect(workspace.message.contains("storage charges continue"))
    }

    @Test func aPodThatCameBackWithItsOwnDiskIsRecordedAsKeepingIt() throws {
        let body = #"{"id":"p","status":"RUNNING","cost":1,"gpu":{"count":1},"mounts":"#
        let disk = try JSONDecoder().decode(RentedPod.self, from: Data(
            (body + #"{"persistent":{"size":120,"path":"/workspace"}}}"#).utf8
        ))
        let none = try JSONDecoder().decode(RentedPod.self, from: Data((body + "{}}").utf8))
        #expect(disk.keepsNoFiles == false)
        #expect(none.keepsNoFiles == true)
        let workspace = makeIsolatedWorkspace()
        let kept = SavedPod(pod: disk, started: Date(), hourlyRate: 1, budget: 1, trainer: "aitoolkit", runID: "")
        #expect(workspace.keptStorageCost(
            SavedPod(
                pod: disk, started: Date(), hourlyRate: 1, budget: 1, trainer: "aitoolkit", runID: "",
                volumeID: "pod:p"
            )
        ).contains("120 GB"))
        #expect(kept.keptDiskGB == 120)
    }

    @Test func savingACheckpointPreservesOneGigabyteOfFreeSpace() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let name = "lora_000000300.safetensors"
        let bytes = Self.checkpoint(300)
        let minimum = Int64(bytes.count) + 1_000_000_000
        await rental.transport.files([Self.listed(name, bytes, minute: 1)])
        await rental.downloader.serve([name: bytes])
        let requests = await rental.downloader.requests.count
        rental.workspace.checkpointFreeBytes = { _ in minimum - 1 }
        await #expect(throws: StudioError.self) { try await rental.workspace.deliverCheckpoints() }
        #expect(await rental.downloader.requests.count == requests)
        #expect(rental.saved(name) == nil)
        #expect(rental.workspace.undeliveredCheckpoint?.path == name)

        rental.workspace.checkpointFreeBytes = { _ in minimum }
        try await rental.workspace.deliverCheckpoints()
        #expect(rental.saved(name) == bytes)
        #expect(rental.workspace.undeliveredCheckpoint == nil)
    }

    @Test func aSpendingStopKeepsEveryFinishedCheckpointAlreadyOnTheMac() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let (first, second) = (Self.checkpoint(300), Self.checkpoint(600))
        let halfWritten = Self.checkpoint(900).dropLast()
        await rental.transport.files([
            Self.listed("lora_000000300.safetensors", first, minute: 1),
            Self.listed("lora_000000600.safetensors", second, minute: 2),
            Self.listed("lora_000000900.safetensors", Data(halfWritten), minute: 3),
        ])
        await rental.downloader.serve([
            "lora_000000300.safetensors": first, "lora_000000600.safetensors": second,
            "lora_000000900.safetensors": Data(halfWritten),
        ])
        try await workspace.deliverCheckpoints()
        #expect(workspace.result?.state == .training)
        #expect(rental.saved("lora_000000300.safetensors") == first)
        #expect(rental.saved("lora_000000600.safetensors") == second)
        #expect(rental.saved("lora_000000900.safetensors") == nil)
        #expect(workspace.checkpointStatus?.contains("step 600") == true)

        let downloads = await rental.downloader.requests.count
        workspace.saved?.started = Date().addingTimeInterval(-3600)
        workspace.saved?.budget = 0.01
        try await workspace.enforceLimits()
        #expect(!workspace.hasRunningPod)
        // The limit stops the GPU at once; it does not wait for another copy.
        #expect(await rental.downloader.requests.count == downloads)
        #expect(workspace.result?.state == .saved(folder: rental.folder.path))
        #expect(workspace.message.contains("step 600"))
        #expect(workspace.undeliveredPodOutputs.isEmpty)
        let record = ProjectTrainingRecord.load(from: rental.project)
        #expect(record.runs.last?.retrievedCheckpoint?.path == "lora_000000600.safetensors")
        #expect(record.runs.last?.localSavedFolder == rental.folder.path)
    }

    @Test func aRequestedStopSavesTheNewestCheckpointFirstOrRefuses() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let weights = Self.checkpoint(300)
        await rental.transport.files([Self.listed("lora_000000300.safetensors", weights, minute: 1)])
        await workspace.stopEverything()
        #expect(workspace.hasRunningPod)
        #expect(await rental.transport.stopCalls == 0)
        #expect(workspace.outputsLostByStopping == ["the checkpoint step 300"])
        #expect(workspace.stopNeedsDecision)

        await rental.downloader.serve(["lora_000000300.safetensors": weights])
        await workspace.stopEverything()
        #expect(!workspace.hasRunningPod)
        #expect(rental.saved("lora_000000300.safetensors") == weights)
        #expect(workspace.result?.state == .saved(folder: rental.folder.path))
    }

    @Test func stoppingWithoutSavingRecordsTheLossInsteadOfWaitingForIt() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        await rental.transport.files([
            Self.listed("lora_000000300.safetensors", Self.checkpoint(300), minute: 1),
        ])
        await workspace.stopEverything(discardingPendingResult: true)
        #expect(!workspace.hasRunningPod)
        #expect(workspace.result?.state == .failed)
        #expect(workspace.message.contains("no saved checkpoint"))
        #expect(workspace.undeliveredPodOutputs.isEmpty)
        #expect(preferences.data(forKey: GPUWorkspace.pendingResultKey) == nil)
    }

    @Test func aPodThatStopsItselfSettlesTheRunWhenTheAppNextLooks() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let weights = Self.checkpoint(300)
        await rental.transport.files([Self.listed("lora_000000300.safetensors", weights, minute: 1)])
        await rental.downloader.serve(["lora_000000300.safetensors": weights])
        try await rental.workspace.deliverCheckpoints()

        let reopened = makeWorkspace(rental.transport, preferences, downloader: rental.downloader)
        try reopened.configure(runpodKey: "fixture", hubToken: "", imageName: "")
        reopened.monitorTask?.cancel()
        reopened.projectFolder = rental.project
        #expect(reopened.usesTemporaryStorage)
        try await rental.workspace.provider?.stop(id: "test")
        await reopened.refresh()
        #expect(!reopened.hasRunningPod)
        #expect(reopened.result?.state == .saved(folder: rental.folder.path))
        #expect(!reopened.message.contains("Workspace files remain"))
    }

    @Test func hubRunsCountACheckpointAsSafeOnlyOnceTheRepositoryHoldsIt() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences, hub: true)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        try #require(workspace.result?.destination == .hub)
        let listed = Self.listed("lora_000000300.safetensors", Self.checkpoint(300), minute: 1)
        await rental.transport.files([listed], hasPendingCheckpoints: true)
        await workspace.stopEverything()
        #expect(workspace.hasRunningPod)
        #expect(workspace.stopNeedsDecision)

        await rental.transport.publish([listed])
        await workspace.stopEverything()
        #expect(!workspace.hasRunningPod)
        #expect(await rental.downloader.requests.isEmpty)
        #expect(workspace.result?.state == .pushed(repo: "me/lora"))
    }

    @Test func aHubCheckpointThePodNeverUploadedIsCopiedToTheMac() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences, hub: true)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let weights = Self.checkpoint(300)
        // The pod reports nothing pending, and the repository does not have the file either.
        await rental.transport.files(
            [Self.listed("lora_000000300.safetensors", weights, minute: 1)], hasPendingCheckpoints: false
        )
        await rental.downloader.serve(["lora_000000300.safetensors": weights])
        await workspace.stopEverything()
        #expect(!workspace.hasRunningPod)
        #expect(rental.saved("lora_000000300.safetensors") == weights)
        #expect(workspace.result?.state == .saved(folder: rental.folder.path))
    }

    @Test func aKeptCheckpointThePodNeverUploadedIsNotLostBehindANewerPublishedOne() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences, hub: true)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let weights = Self.checkpoint(300)
        let kept = Self.listed("_kept/lora_000000300.safetensors", weights, minute: 1)
        let newest = Self.listed("lora_000000600.safetensors", Self.checkpoint(600), minute: 2)
        await rental.transport.files([kept, newest], hasPendingCheckpoints: false)
        await rental.transport.publish([newest])
        await workspace.stopEverything()
        #expect(workspace.hasRunningPod)
        #expect(workspace.outputsLostByStopping == ["the checkpoint step 300"])

        await rental.downloader.serve(["lora_000000300.safetensors": weights])
        await workspace.stopEverything()
        #expect(!workspace.hasRunningPod)
        #expect(rental.saved("_kept/lora_000000300.safetensors") == weights)
        #expect(workspace.result?.state == .pushed(repo: "me/lora"))
    }

    @Test func theSameWeightsInAnotherPlaceDoNotCountAsDelivered() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences, hub: true)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let listed = Self.listed("lora_000000300.safetensors", Self.checkpoint(300), minute: 1)
        await rental.transport.files([listed], hasPendingCheckpoints: true)
        await rental.transport.publish([listed])
        // An earlier run sent identical weights to another repository and another results folder.
        workspace.result?.outputRepo = "me/earlier"
        try await workspace.deliverCheckpoints()
        workspace.deliveredCheckpoints["/results/earlier/" + listed.path] = listed.sha256
        #expect(workspace.undeliveredCheckpoint == nil)

        workspace.result?.outputRepo = "me/lora"
        workspace.result?.deliveredCheckpoint = nil
        await rental.transport.publish([])
        await workspace.stopEverything()
        #expect(workspace.hasRunningPod)
        #expect(workspace.outputsLostByStopping == ["the checkpoint step 300"])
        await workspace.stopEverything(discardingPendingResult: true)
        #expect(workspace.result?.state == .failed)
    }

    @Test func anOlderUploadDoesNotReplaceANewerCheckpointOnTheMac() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences, hub: true)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let weights = Self.checkpoint(600)
        let older = Self.listed("lora_000000300.safetensors", Self.checkpoint(300), minute: 1)
        await rental.transport.files(
            [older, Self.listed("lora_000000600.safetensors", weights, minute: 2)], hasPendingCheckpoints: false
        )
        await rental.transport.publish([older])
        await rental.downloader.serve(["lora_000000600.safetensors": weights])
        try await workspace.deliverCheckpoints()
        try await workspace.deliverCheckpoints()
        #expect(workspace.result?.deliveredCheckpoint?.file.path == "lora_000000600.safetensors")
        await workspace.stopEverything()
        #expect(workspace.result?.state == .saved(folder: rental.folder.path))
    }

    @Test func aHalfWrittenCheckpointDoesNotHideThatTheOneBeforeItWasNotSaved() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let halfWritten = Data(Self.checkpoint(600).dropLast())
        await rental.transport.files([
            Self.listed("lora_000000300.safetensors", Self.checkpoint(300), minute: 1),
            Self.listed("lora_000000600.safetensors", halfWritten, minute: 2),
        ])
        await rental.downloader.serve(["lora_000000600.safetensors": halfWritten])
        await workspace.stopEverything()
        #expect(workspace.hasRunningPod)
        #expect(workspace.outputsLostByStopping == ["the checkpoint step 300"])
        await workspace.stopEverything(discardingPendingResult: true)
    }

    @Test func aFinishedRunSavesItsModelEvenWhenAnEarlierCheckpointCannotBeCopied() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let rental = try await train(preferences)
        defer { try? FileManager.default.removeItem(at: rental.project) }
        let workspace = rental.workspace
        let (early, final) = (Self.checkpoint(300), Self.checkpoint(900))
        await rental.transport.files([
            Self.listed("lora_000000300.safetensors", early, minute: 1),
            Self.listed("lora_000000600.safetensors", Self.checkpoint(600), minute: 2),
            Self.listed("lora.safetensors", final, minute: 3),
        ])
        await rental.downloader.serve(["lora_000000300.safetensors": early, "lora.safetensors": final])
        await rental.transport.finish("trainer-aitoolkit", state: "exited")
        await workspace.refresh()
        await workspace.retrievalTask?.value
        #expect(workspace.result?.state == .saved(folder: rental.folder.path))
        #expect(rental.saved("lora.safetensors") == final)
        #expect(rental.saved("lora_000000300.safetensors") == early)
        #expect(workspace.message.contains("1 earlier checkpoint could not be copied"))
        await workspace.stopEverything()
    }

    @Test func rentingAnotherRemovesTheEmptyPodInsteadOfKeepingIt() async throws {
        let workspace = makeIsolatedWorkspace()
        await workspace.refreshOffers()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        let first = try #require(workspace.pod?.id)
        await workspace.stopEverything()
        await workspace.rent()
        workspace.monitorTask?.cancel()
        #expect(workspace.pod?.id != first)
        #expect(workspace.keptPods.isEmpty)
        #expect(try await workspace.provider?.exists(id: first) == false)
        await workspace.stopEverything()
    }
}
