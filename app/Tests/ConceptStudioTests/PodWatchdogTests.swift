import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
@Suite("Pod-side spending-cap and idle watchdog")
struct PodWatchdogTests {
    @Test func secureCloudArmsWatchdogWithKeyAndNeverBakesKeyIntoPodEnv() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let createBody = try #require(await inner.createBodies.first)
        let createData = JSONValue.object(createBody).pythonDumpsData()
        let serializedCreate = try #require(String(data: createData, encoding: .utf8))
        #expect(!serializedCreate.contains("rpa_secret_test_key"))
        #expect(createBody["env"]?.objectValue?["RUNPOD_API_KEY"] == nil)

        #expect(workspace.agentSupportsWatchdog)
        #expect(workspace.podWatchdogArmed)
        #expect(workspace.podCanSelfStop)
        #expect(workspace.podWatchdogProtectsOffline)
        #expect(workspace.watchdogProtection == .cloudProtected)
        #expect(workspace.watchdogProtection.summary.contains("Protected on the cloud GPU"))
        #expect(workspace.trainingBudgetProtectionNote.contains("Protected on the cloud GPU"))

        let firstPut = try #require(await transport.watchdogPutBodies.first)
        #expect(firstPut["enabled"] == .bool(true))
        #expect(firstPut["budget_usd"]?.doubleValue == 10)
        #expect(firstPut["hourly_rate_usd"]?.doubleValue == 1)
        #expect(firstPut["idle_minutes"]?.intValue == 15)
        #expect(firstPut["keep_running_when_idle"] == .bool(false))
        #expect(firstPut["outputs_unsettled"] == .bool(false))
        #expect(firstPut["pod_id"]?.stringValue == "test")
        #expect(firstPut["runpod_api_key"]?.stringValue == "rpa_secret_test_key")
        #expect(firstPut["runpod_stop_url"] == nil)

        // Renting ends by noting activity and queueing an idle-reset sync; let it land before counting.
        await workspace.syncWatchdogNow()
        let putCountAfterArm = await transport.watchdogPutBodies.count
        await workspace.refresh()
        #expect(await transport.watchdogPutBodies.count == putCountAfterArm)
        #expect(await transport.watchdogGetCalls >= 2)
    }

    @Test func communityCloudArmsWatchdogWithoutKeyAndShowsHonestMacCopy() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.community, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(workspace.agentSupportsWatchdog)
        #expect(workspace.podWatchdogArmed)
        #expect(!workspace.podCanSelfStop)
        #expect(!workspace.podWatchdogProtectsOffline)
        #expect(workspace.watchdogProtection == .communityCloudMacEnforced)
        #expect(workspace.watchdogProtection.summary.contains("Enforced from this Mac"))
        #expect(workspace.watchdogProtection.summary.contains("Community Cloud"))
        #expect(workspace.watchdogProtection.summary.contains("RunPod API key"))

        let puts = await transport.watchdogPutBodies
        #expect(!puts.isEmpty)
        for put in puts {
            #expect(put["runpod_api_key"] == nil)
            #expect(put["enabled"] == .bool(true))
        }
    }

    @Test func macEnforcedCommunityRentalStartsComputeTrainingWithoutSendingAStopKey() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let folder = temporaryTestDirectory("community-compute-training")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (workspace, _, transport) = try await rentWatchdogPod(.community, preferences: preferences)
        workspace.projectFolder = try await captionedUploadProject(at: folder).directory
        let jobs = ComputeJobTests.withGrants()
        workspace.computeJobs = jobs

        await workspace.train(datasetRepo: "")

        #expect(jobs.records.first?.state == .running)
        #expect(workspace.watchdogStatus?.runBudgetID == jobs.records.first?.remoteID)
        #expect(workspace.watchdogProtection == .communityCloudMacEnforced)
        #expect(await transport.watchdogPutBodies.allSatisfy { $0["runpod_api_key"] == nil })
        await workspace.stopEverything(discardingPendingResult: true)
    }

    @Test(arguments: [true, false])
    func olderImageFallsBackCleanlyToMacEnforcement(omitField: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentWatchdogPod(
            .secure, watchdogSupported: false, healthOmitsWatchdog: omitField, preferences: preferences
        )

        #expect(await transport.healthCalls == 1)
        #expect(!workspace.agentSupportsWatchdog)
        #expect(!workspace.podWatchdogArmed)
        #expect(!workspace.podCanSelfStop)
        #expect(await transport.watchdogPutBodies.isEmpty)
        #expect(workspace.watchdogProtection == .olderImageMacEnforced)
        #expect(workspace.watchdogProtection.summary.contains("Enforced from this Mac"))

        workspace.saved?.started = watchdogBillingDate.addingTimeInterval(-40000)
        try await workspace.enforceLimits()
        #expect(!workspace.hasRunningPod)
        #expect(await inner.stopCalls == 1)
    }

    @Test func raisingBudgetAndChangingIdleSettingsSyncsLiveWithoutResendingKey() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(workspace.raiseBudget(to: 25))
        await workspace.watchdogSyncTask?.value
        let raised = try #require(await transport.watchdogPutBodies.last)
        #expect(raised["budget_usd"]?.doubleValue == 25)
        #expect(raised["runpod_api_key"] == nil)

        workspace.keepsRunningWhenIdle = true
        await workspace.watchdogSyncTask?.value
        let keepRunning = try #require(await transport.watchdogPutBodies.last)
        #expect(keepRunning["keep_running_when_idle"] == .bool(true))
        #expect(keepRunning["runpod_api_key"] == nil)

        workspace.idleMinutes = 0
        #expect(workspace.idleMinutes == 1)
        await workspace.watchdogSyncTask?.value
        let clampedLow = try #require(await transport.watchdogPutBodies.last)
        #expect(clampedLow["idle_minutes"]?.intValue == 1)

        workspace.idleMinutes = 99999
        #expect(workspace.idleMinutes == GPUWorkspace.maxWatchdogIdleMinutes)
        await workspace.watchdogSyncTask?.value
        let clampedHigh = try #require(await transport.watchdogPutBodies.last)
        #expect(clampedHigh["idle_minutes"]?.intValue == GPUWorkspace.maxWatchdogIdleMinutes)
    }

    @Test(arguments: ["SECURE", "COMMUNITY", nil])
    func reconcileRespectsCloudTrustBoundaryOnAdoption(cloud: String?) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        let vetted = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.6.0"
        let cloudField = cloud.map { #","cloud":"\#($0)""# } ?? ""
        await inner.list([
            #"{"id":"test","name":"ConceptStudio-alpha","status":"RUNNING","cost":1.5,"gpu":{"count":1}"#
                + cloudField + #","image":"\#(vetted)"}"#,
        ])
        let transport = WatchdogAgentTransport(inner, watchdogSupported: true)
        await transport.overridePodMetadata(cloud: cloud, image: vetted)
        let workspace = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in "restored-token" },
            billingDate: { watchdogBillingDate }
        )
        workspace.keepsRunningWhenIdle = true
        workspace.provider = RunPodProvider(key: "rpa_adopt_key", transport: transport)
        await workspace.reconcile()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(!workspace.keepsRunningWhenIdle)
        let puts = await transport.watchdogPutBodies
        let put = try #require(puts.first)
        #expect(puts.dropFirst().allSatisfy { $0["runpod_api_key"] == nil })
        #expect(put["keep_running_when_idle"] == .bool(false))
        if cloud == "SECURE" {
            #expect(put["runpod_api_key"]?.stringValue == "rpa_adopt_key")
            #expect(workspace.podCanSelfStop)
            #expect(workspace.watchdogProtection == .cloudProtected)
        } else {
            #expect(put["runpod_api_key"] == nil)
            #expect(!workspace.podCanSelfStop)
            #expect(workspace.watchdogProtection == (cloud == "COMMUNITY"
                    ? .communityCloudMacEnforced : .unknownCloudMacEnforced))
        }
    }

    @Test func quitPromptCopyAccuratelyReflectsPodSelfStopProtectionAndDiskCustody() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (secureWorkspace, _, _) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await secureWorkspace.stopEverything(discardingPendingResult: true) } }

        let protectedWork = StudioPrompt.RunningWork(
            hasRunningPod: true,
            hourlyRate: 1.5,
            spent: 0.75,
            offerKeepRunning: true,
            purpose: .quit,
            podWatchdogProtects: secureWorkspace.podWatchdogProtectsOffline
        )
        let protectedPrompt = StudioPrompt(kind: .stopWork(protectedWork), reply: StudioPromptReply())
        #expect(protectedWork.podWatchdogProtects)
        #expect(protectedPrompt.confirmIsDefault)
        #expect(protectedPrompt.message.contains(StudioMoney.format(1.5)))
        #expect(protectedPrompt.message.contains("keeps your spending limit and idle stop armed"))
        #expect(protectedPrompt.message.contains(
            "If training finishes while ConceptStudio is closed, the cloud GPU stops after its idle limit "
                + "and keeps your model on its disk until you reconnect."
        ))
        #expect(!protectedPrompt.message.contains("are not enforced"))

        let (commPrefs, commSuite) = try temporaryPreferences()
        defer { commPrefs.removePersistentDomain(forName: commSuite) }
        let (communityWorkspace, _, _) = try await rentWatchdogPod(.community, preferences: commPrefs)
        defer { Task { await communityWorkspace.stopEverything(discardingPendingResult: true) } }

        let communityWork = StudioPrompt.RunningWork(
            hasRunningPod: true,
            hourlyRate: 0.5,
            spent: 0.1,
            offerKeepRunning: true,
            purpose: .quit,
            podWatchdogProtects: communityWorkspace.podWatchdogProtectsOffline
        )
        let communityPrompt = StudioPrompt(kind: .stopWork(communityWork), reply: StudioPromptReply())
        #expect(!communityWork.podWatchdogProtects)
        #expect(communityPrompt.confirmIsDefault)
        #expect(communityPrompt.message.contains("are not enforced"))
    }
}
