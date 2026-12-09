import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
@Suite("Pod operator and native spending limits")
struct PodWatchdogRentalPolicyTests {
    @Test(arguments: [ComputeJob.Kind.referenceBuild, .upscale])
    func aServiceJobClaimsItsCeilingAndTheMacStopsAtTheSameLimit(_ kind: ComputeJob.Kind) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (gpu, _, _) = try await rentWatchdogPod(.secure, preferences: preferences)
        let podID = try #require(gpu.pod?.id)
        var job = ComputeJob(kind: kind, origin: URL(fileURLWithPath: "/fixture"), state: .preparing)
        job.podID = podID
        job.remoteID = "reference-or-upscale"
        job.ceiling = 0.6
        gpu.computeJobs = ComputeJobList(records: [job])
        let owner = WatchdogRunClaim(runID: "reference-or-upscale", previousRunID: nil)
        await gpu.scheduleWatchdogSync(.runAdmitted(owner))?.value
        #expect(gpu.watchdogStatus?.runBudgetID == "reference-or-upscale")
        #expect(gpu.watchdogStatus?.runStopAtUSD == 0.6)
        #expect(gpu.podWatchdogPolicyMatches)
        try await gpu.enforceLimits(now: watchdogBillingDate.addingTimeInterval(3600))
        #expect(!gpu.hasRunningPod)
    }

    @Test(arguments: [false, true])
    func operatorCutSurvivesColdReopenAndOnlyAConfirmedRentalRaiseRelaxesIt(
        observedBeforeReopen: Bool
    ) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (original, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        #expect(original.activeBudget == 10)
        original.persist()
        await transport.setOperatorRentalBudget(2)
        if observedBeforeReopen {
            await original.refresh()
            await original.watchdogSyncTask?.value
            #expect(original.activeBudget == 2 && original.budget == 2)
            let data = try #require(preferences.data(forKey: GPUWorkspace.activePodKey))
            #expect(try JSONDecoder().decode(SavedPod.self, from: data).budget == 2)
        } else {
            #expect(original.activeBudget == 10)
        }
        let reopened = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in original.agentToken },
            billingDate: { watchdogBillingDate }
        )
        reopened.reconciled = true
        try reopened.configure(runpodKey: "rpa_secret_test_key", hubToken: "")
        await reopened.refresh()
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        await reopened.watchdogSyncTask?.value
        #expect(reopened.activeBudget == 2 && reopened.budget == 2)
        #expect(reopened.watchdogStatus?.budgetUSD == 2)
        let persisted = try #require(preferences.data(forKey: GPUWorkspace.activePodKey))
        #expect(try JSONDecoder().decode(SavedPod.self, from: persisted).budget == 2)
        #expect(await transport.watchdogPutBodies.allSatisfy { $0["allow_rental_budget_increase"] != .bool(true) })

        #expect(reopened.raiseBudget(to: 5))
        await reopened.watchdogSyncTask?.value
        let acknowledged = try #require(await transport.watchdogPutBodies.last)
        #expect(acknowledged["budget_usd"]?.doubleValue == 5)
        #expect(acknowledged["allow_rental_budget_increase"] == .bool(true))
        #expect(reopened.watchdogStatus?.budgetUSD == 5 && reopened.activeBudget == 5)
        reopened.idleMinutes += 1
        await reopened.watchdogSyncTask?.value
        let routine = try #require(await transport.watchdogPutBodies.last)
        #expect(routine["allow_rental_budget_increase"] != .bool(true))
    }

    @Test(arguments: [false, true])
    func finishingTrainingReleasesOnlyItsOwnCeiling(operatorTightensRental: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        let writesBeforeAdmission = await transport.watchdogPutBodies.count
        beginRun("scoped-run", on: workspace)
        await workspace.watchdogSyncTask?.value
        let admissionWrites = await transport.watchdogPutBodies.dropFirst(writesBeforeAdmission)
        let started = try #require(admissionWrites.first {
            $0["run_budget_id"] == .string("scoped-run") && $0["expected_run_budget_id"] != nil
        })
        #expect(started["budget_usd"]?.doubleValue == 10 && started["run_stop_at_usd"]?.doubleValue == 1)
        #expect(started["run_budget_id"] == .string("scoped-run"))
        #expect(started["expected_run_budget_id"] == .null)
        #expect(workspace.watchdogStatus?.budgetUSD == 1)

        if operatorTightensRental { await transport.setOperatorRentalBudget(2) }
        await workspace.syncWatchdogNow()
        let expectedRental = operatorTightensRental ? 2.0 : 10.0
        #expect(workspace.activeBudget == expectedRental)
        #expect(workspace.watchdogStatus?.budgetUSD == 1)
        #expect(workspace.raiseRunBudget(to: 1.5))
        await workspace.watchdogSyncTask?.value
        let runRaise = try #require(await transport.watchdogPutBodies.last)
        #expect(runRaise["allow_rental_budget_increase"] != .bool(true))
        #expect(workspace.watchdogStatus?.budgetUSD == 1.5)

        workspace.updateResult(.saved(folder: "/fixture"))
        await workspace.watchdogSyncTask?.value
        let finished = try #require(await transport.watchdogPutBodies.last)
        #expect(finished["run_stop_at_usd"] == .null)
        #expect(finished["run_budget_id"] == .string("scoped-run"))
        #expect(finished["budget_usd"]?.doubleValue == expectedRental)
        #expect(finished["allow_rental_budget_increase"] != .bool(true))
        #expect(workspace.activeBudget == expectedRental && workspace.watchdogStatus?.budgetUSD == expectedRental)
    }

    @Test func legacyWatchdogRetainsAnOperatorLimitWithoutNativePolicyWrites() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(
            .secure, scopedBudgetsSupported: false, preferences: preferences
        )
        await transport.seedRemoteWatchdog(budget: 2)
        await workspace.refresh()
        workspace.idleMinutes += 1
        await workspace.watchdogSyncTask?.value
        #expect(workspace.activeBudget == 2 && workspace.watchdogStatus?.budgetUSD == 2)
        #expect(await transport.watchdogPutBodies.isEmpty)
        #expect(!workspace.podWatchdogProtectsOffline)
        #expect(workspace.watchdogProtection.summary.contains("this Mac"))
    }

    @Test func adoptingAnUnknownActiveRunPreservesItsDistinctCeilingAcrossSettingsAndRelaunch() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true)
        let image = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.6.0"
        await inner.list([
            #"{"id":"test","name":"ConceptStudio-orphan","status":"RUNNING","cost":1,"gpu":{"count":1},"#
                + #""cloud":"SECURE","image":"\#(image)"}"#,
        ])
        let transport = WatchdogAgentTransport(inner)
        await transport.overridePodMetadata(cloud: "SECURE", image: image)
        await transport.seedRemoteWatchdog(budget: 10, run: ("other-run", 1))
        let adopted = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in "fixture-agent" },
            billingDate: { watchdogBillingDate }
        )
        adopted.provider = RunPodProvider(key: "fixture", transport: transport)
        await adopted.reconcile()
        await adopted.refresh()
        adopted.monitorTask?.cancel()
        await adopted.monitorTask?.value
        adopted.idleMinutes = 7
        await adopted.watchdogSyncTask?.value
        #expect(adopted.saved?.budget == 10 && adopted.saved?.adoptedRunStopAtUSD == 1)
        #expect(adopted.runHistory.isEmpty && adopted.watchdogStatus?.budgetUSD == 1)

        let reopened = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in "fixture-agent" },
            billingDate: { watchdogBillingDate }
        )
        reopened.reconciled = true
        try reopened.configure(runpodKey: "fixture", hubToken: "")
        await reopened.refresh()
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        await reopened.watchdogSyncTask?.value
        #expect(reopened.saved?.budget == 10 && reopened.saved?.adoptedRunStopAtUSD == 1)
        #expect(reopened.watchdogStatus?.rentalBudgetUSD == 10 && reopened.watchdogStatus?.budgetUSD == 1)
        #expect(reopened.watchdogStatus?.runStopAtUSD == 1)
        let writes = await transport.watchdogPutBodies
        #expect(!writes.isEmpty)
        #expect(writes.allSatisfy {
            $0["run_stop_at_usd"] == nil && $0["allow_rental_budget_increase"] == .bool(false)
        })
    }

    @Test(arguments: [false, true])
    func podScopedKeyCannotProtectACapWithMissingCarriedSpend(fromPriorRunningObservation: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(
            .secure,
            watchdogPodKey: true,
            preferences: preferences
        )
        let now = watchdogBillingDate
        workspace.saved?.accruedGPUCostUSD = fromPriorRunningObservation ? 0 : 4
        workspace.saved?.started = fromPriorRunningObservation ? now.addingTimeInterval(-4 * 3600) : now
        workspace.saved?.lastObservedRunningAt = now
        workspace.saved?.lastObservedGPUCostUSD = 4
        workspace.persist()
        await transport.changeRemotePolicy(["estimated_spent_usd": .double(0), "spent_before_arm_usd": .double(0)])
        await transport.setPutFails(true)
        await workspace.syncWatchdogNow()
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        session.gpu = workspace
        #expect(workspace.watchdogStatus?.budgetUSD == 10 && workspace.watchdogStatus?.estimatedSpentUSD == 0)
        #expect(!workspace.podWatchdogProtectsOffline && !session.runningWork(for: .quit).podWatchdogProtects)
        await transport.setPutFails(false)
        await workspace.syncWatchdogNow()
        let corrected = try #require(await transport.watchdogPutBodies.last)
        #expect((corrected["spent_before_arm_usd"]?.doubleValue ?? 0) >= 4)
        #expect(corrected["runpod_api_key"] == nil)
        #expect(workspace.podWatchdogProtectsOffline && session.runningWork(for: .quit).podWatchdogProtects)
    }

    @Test func idleManagedMacCannotClearARunInstalledByAnotherMac() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        let priorWrites = await transport.watchdogPutBodies.count
        await transport.setRemoteRunBudget(id: "other-run", stopAt: 1)
        workspace.idleMinutes += 1
        await workspace.watchdogSyncTask?.value
        #expect(workspace.watchdogStatus?.budgetUSD == 1 && workspace.activeBudget == 10)
        let writes = await transport.watchdogPutBodies.dropFirst(priorWrites)
        #expect(!writes.isEmpty && writes.allSatisfy { $0["run_stop_at_usd"] == nil })
        let agent = try #require(workspace.agent)
        #expect(try await agent.watchdogStatus().runStopAtUSD == 1)
    }

    @Test func settlingRunADoesNotClearAConcurrentRunBWithTheSameCeiling() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        beginRun("run-a", on: workspace)
        await workspace.watchdogSyncTask?.value
        #expect(workspace.watchdogStatus?.runStopAtUSD == 1)
        let read = await transport.delayNextReply("GET", "/watchdog")
        workspace.updateResult(.saved(folder: "/fixture"))
        try await read.awaitArrival(during: workspace.watchdogSyncTask)
        await transport.setRemoteRunBudget(id: "run-b", stopAt: 1)
        await read.release()
        await workspace.watchdogSyncTask?.value
        let clear = try #require(await transport.watchdogPutBodies.last)
        #expect(clear["run_stop_at_usd"] == .null && clear["run_budget_id"] == .string("run-a"))
        let agent = try #require(workspace.agent)
        let live = try await agent.watchdogStatus()
        #expect(live.rentalBudgetUSD == 10 && live.runStopAtUSD == 1 && live.budgetUSD == 1)
        #expect(live.runBudgetID == "run-b")
        workspace.idleMinutes += 1
        await workspace.watchdogSyncTask?.value
        #expect(workspace.watchdogStatus?.budgetUSD == 1)
    }

    @Test func delayedPositiveRunAUpdateCannotReplaceATighterRunB() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        beginRun("run-a", on: workspace, budget: 5)
        await workspace.watchdogSyncTask?.value
        #expect(workspace.watchdogStatus?.runBudgetID == "run-a")
        let read = await transport.delayNextReply("GET", "/watchdog")
        workspace.idleMinutes += 1
        try await read.awaitArrival(during: workspace.watchdogSyncTask)
        await transport.setRemoteRunBudget(id: "run-b", stopAt: 1)
        await read.release()
        await workspace.watchdogSyncTask?.value
        let stale = try #require(await transport.watchdogPutBodies.last)
        #expect(stale["run_stop_at_usd"]?.doubleValue == 5 && stale["run_budget_id"] == .string("run-a"))
        #expect(stale["expected_run_budget_id"] == nil)
        let agent = try #require(workspace.agent)
        let live = try await agent.watchdogStatus()
        #expect(live.runBudgetID == "run-b" && live.budgetUSD == 1)
        await workspace.syncWatchdogNow()
        #expect(workspace.watchdogStatus?.runBudgetID == "run-b" && workspace.watchdogStatus?.budgetUSD == 1)
    }

    private func beginRun(_ id: String, on workspace: GPUWorkspace, budget: Double = 1) {
        workspace.runID = id
        workspace.trainingState = "Preparing inputs"
        workspace.result = TrainingResult(
            runID: id, outputRepo: "", destination: .download, volumeID: workspace.currentVolumeID, state: .training
        )
        workspace.recordStartedRun(
            datasetRepo: "fixture/media",
            params: [:],
            resumed: false,
            budget: budget,
            baseline: 0
        )
        workspace.persist()
    }
}

extension PodWatchdogTests {
    @Test func perRunBudgetAndOutputCustodySyncTightestCapAndSettlement() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let weights = Data("trained weights".utf8)
        let downloader = FakeDownloader([:])
        let (workspace, inner, transport) = try await rentWatchdogPod(
            .secure, preferences: preferences, downloader: downloader
        )
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let project = try await captionedUploadProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        workspace.projectFolder = project.directory
        workspace.saved?.accruedGPUCostUSD = 2.0
        workspace.saved?.started = watchdogBillingDate
        #expect(workspace.raiseBudget(to: 20))
        await workspace.watchdogSyncTask?.value

        workspace.runBudget = 3.0
        await workspace.train(datasetRepo: "test/images")
        await workspace.watchdogSyncTask?.value

        let duringRun = try #require(await transport.watchdogPutBodies.last)
        #expect(duringRun["budget_usd"]?.doubleValue == 20)
        let runCap = try #require(duringRun["run_stop_at_usd"]?.doubleValue)
        #expect(runCap >= 4.9 && runCap <= 5.2)
        #expect(duringRun["outputs_unsettled"] == .bool(true))

        #expect(workspace.raiseRunBudget(to: 6.0))
        await workspace.watchdogSyncTask?.value
        let raisedRun = try #require(await transport.watchdogPutBodies.last)
        #expect(raisedRun["budget_usd"]?.doubleValue == 20)
        let raisedCap = try #require(raisedRun["run_stop_at_usd"]?.doubleValue)
        #expect(raisedCap >= 7.9 && raisedCap <= 8.2)

        let runID = workspace.runID
        let writesBeforeFinish = await transport.watchdogPutBodies.count
        await inner.files([
            RunFile(path: "\(runID)/\(runID).safetensors", size: weights.count, sha256: sha256(weights)),
        ])
        await downloader.serve(["\(runID).safetensors": weights])
        await inner.finish("trainer-aitoolkit", state: "exited")
        await workspace.refresh()
        await workspace.retrievalTask?.value
        guard case .saved = workspace.result?.state else { Issue.record("The trained result was not saved"); return }
        await workspace.watchdogSyncTask?.value

        let afterCollect = try #require(await transport.watchdogPutBodies.last)
        #expect(afterCollect["budget_usd"]?.doubleValue == 20)
        let settlementWrites = await transport.watchdogPutBodies.dropFirst(writesBeforeFinish)
        #expect(settlementWrites.contains { $0["run_stop_at_usd"] == .null && $0["run_budget_id"] == .string(runID) })
        #expect(workspace.watchdogStatus?.runStopAtUSD == nil)
        #expect(afterCollect["outputs_unsettled"] == .bool(false))
    }
}
