import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

extension RunPodServerlessTests {
    @Test func noRefPackSubmissionWhenTheAttemptCannotBeSaved() async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let provider = RunPodProvider(key: "build-fixture", transport: wire)
        session.gpu.provider = provider
        session.compute.presentRefPackEndpointNotice = { true }
        session.compute.jobs.save = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        var build = ComputeJob(kind: .referenceBuild, origin: FileManager.default.temporaryDirectory)
        await #expect(throws: CocoaError.self) {
            _ = try await session.gpu.runServerlessReferenceBuild(
                [:], fileCount: 1, image: "worker-fixture", runpod: provider, build: &build, progress: { _ in }
            )
        }
        #expect(await wire.runRequests == 0)
        #expect(session.compute.jobs.records.isEmpty)
    }

    func verifyInterruptedStream(
        _ session: StudioSession, _ preferences: IsolatedDefaults, _ wire: ServerlessLifecycleWire
    ) async throws {
        let reopened = makeTestSession(preferences: preferences.defaults, computeURL: session.compute.store.url)
        let row = try #require(reopened.compute.interruptedBuild)
        #expect(row.remoteID == "rp-reconnect-1")
        #expect(row.externalEndpoint == session.gpu.savedRefPackEndpoint?.queueURL)
        #expect(row.state == .submitted)
        #expect(reopened.needsCloseConfirmation)
        await #expect(throws: StudioError.self) { try await reopened.checkInterruptedBuild(row, stop: true) }
        #expect(await wire.cancelRequests == 0)
    }

    func verifyReopenedBuild(
        _ session: StudioSession, _ preferences: IsolatedDefaults, _ row: ComputeJob, _ wire: ServerlessLifecycleWire,
        _ request: ReferenceAssetBuildRequest, _ root: URL, _ device: String
    ) async throws {
        let unresolved = device == "lost" || device == "dropped"
        let reopened = makeTestSession(preferences: preferences.defaults, computeURL: session.compute.store.url)
        #expect(reopened.compute.hasServerlessWork == unresolved)
        if unresolved {
            #expect(reopened.compute.interruptedBuild == row)
            #expect(reopened.needsCloseConfirmation)
            reopened.gpu.provider = RunPodProvider(key: "build-fixture", transport: wire)
            reopened.compute.confirmRefPackStop = { _ in false }
            await #expect(throws: CancellationError.self) {
                _ = try await reopened.gpu.buildReferenceAsset(request, in: root, runID: "build") { _ in }
            }
            #expect(await wire.runRequests == 1)
            #expect(reopened.compute.interruptedBuild == row)
            if device == "dropped" {
                try await verifyMissingJob(session, preferences, row)
                await wire.setStatus("CANCELLED")
                try await reopened.checkInterruptedBuild(row, stop: true)
                #expect(await wire.cancelRequests == 2)
            } else {
                await #expect(throws: StudioError.self) { try await reopened.checkInterruptedBuild(row, stop: true) }
                #expect(await wire.cancelRequests == 0)
                try reopened.compute.acknowledgeBuild(row)
            }
            let again = makeTestSession(preferences: preferences.defaults, computeURL: session.compute.store.url)
            #expect(again.compute.jobs.records.first?.state == .failed)
            #expect(!again.compute.hasServerlessWork)
        }
    }

    private func verifyMissingJob(
        _ session: StudioSession, _ preferences: IsolatedDefaults, _ row: ComputeJob
    ) async throws {
        let missing = ServerlessLifecycleWire(streams: [], status: ("MISSING", nil, nil))
        let reopened = makeTestSession(preferences: preferences.defaults, computeURL: session.compute.store.url)
        reopened.gpu.provider = RunPodProvider(key: "build-fixture", transport: missing)
        await #expect(throws: StudioError.self) { try await reopened.checkInterruptedBuild(row, stop: true) }
        #expect(reopened.compute.interruptedBuild == row)
        for answer in [StudioPromptChoice.cancel, .confirm] {
            let check = Task { try await reopened.checkInterruptedBuild(row, stop: false) }
            defer { check.cancel() }
            try #require(await eventually { reopened.pendingPrompt != nil })
            let prompt = try #require(reopened.pendingPrompt)
            #expect(prompt.message.contains("no longer lists job rp-reconnect-1"))
            reopened.answer(prompt, answer)
            if answer == .cancel {
                await #expect(throws: StudioError.self) { try await check.value }
                #expect(reopened.compute.interruptedBuild == row)
            } else {
                try await check.value
                #expect(!reopened.compute.hasServerlessWork)
            }
        }
        #expect(await missing.runRequests == 0)
    }

    @Test(arguments: ["CANCELLED", "IN_PROGRESS"])
    func stopWaitsForARefPackOnItsOriginalAccount(_ status: String) async throws {
        let entered = AsyncStream<Void>.makeStream()
        let wire = ServerlessLifecycleWire(
            streams: [.holdUntilCancelled(entered.continuation)], status: (status, nil, nil)
        )
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults, secrets: MemorySecretStore())
        session.compute.presentRefPackEndpointNotice = { true }
        let provider = RunPodProvider(key: "build-fixture", transport: wire)
        session.gpu.provider = provider
        session.perform("Encoding") {
            defer { entered.continuation.finish() }
            var build = ComputeJob(kind: .referenceBuild, origin: FileManager.default.temporaryDirectory)
            _ = try await session.gpu.runServerlessReferenceBuild(
                [:], fileCount: 1, image: "worker-fixture", runpod: provider, build: &build, progress: { _ in }
            )
        }
        var signal = entered.stream.makeAsyncIterator()
        try #require(await signal.next() != nil)
        #expect(session.hasStoppableCloudWork)
        #expect(!session.runningWork(for: .quit).offerKeepRunning)
        try await verifyInterruptedStream(session, preferences, wire)
        session.gpu.provider = nil
        await session.stopEverything()
        #expect(await wire.cancelRequests == 1)
        #expect(await wire.statusRequests == 1)
        #expect((session.compute.unconfirmedBuildStop != nil) == (status == "IN_PROGRESS"))
        #expect(!session.compute.buildingServerless)
        #expect(session.needsCloseConfirmation == (status == "IN_PROGRESS"))
        if status == "IN_PROGRESS" {
            #expect(await !(session.carryOut(.stop(discardingPendingResult: false))))
            for choice in [StudioPromptChoice.cancel, .confirm] {
                let close = Task { await session.decideClose(.quit) }
                defer { close.cancel() }
                try #require(await eventually { session.pendingPrompt != nil })
                let prompt = try #require(session.pendingPrompt)
                #expect(!prompt.confirmIsDefault)
                #expect(prompt.message == session.compute.unconfirmedBuildStop)
                session.answer(prompt, choice)
                #expect(await (close.value != nil) == (choice == .confirm))
                #expect(session.hasStoppableCloudWork == (choice == .cancel))
                #expect(session.needsCloseConfirmation == (choice == .cancel))
            }
            #expect(await wire.cancelRequests == 1)
        }
    }
}
