@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct CloseWithRecoveryWorkTests {
    /// A failed compute.json write keeps the project from closing, but choosing Stop still stops the training GPU
    /// the app has identified, so it does not keep billing behind the refusal.
    @Test func stopOnCloseStillStopsTheTrainingGPUWhenComputeCannotSave() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        _ = try await connectComputePod(to: session)
        #expect(session.gpu.hasRunningPod)
        let store = session.compute.store
        try? FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: store.url) }
        session.gpu.persist()
        #expect(store.failure != nil && session.compute.hasRecoveryWork)

        #expect(await !session.carryOut(.stop(discardingPendingResult: false)))
        #expect(!session.gpu.hasRunningPod)
    }
}
