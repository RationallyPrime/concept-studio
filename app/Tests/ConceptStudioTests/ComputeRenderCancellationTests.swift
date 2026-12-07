import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// Check job reopens the take with URLSession.shared. Intercept only this test's endpoint there.
private final class ExternalRenderTestProtocol: CockpitComfyTestProtocol {
    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "compute-render-cancel.invalid"
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: [false, true])
    func cancellingComputeStopsWaitingForExternalRender(checkRecordedTake: Bool) async throws {
        let folder = temporaryTestDirectory("external-render-cancel")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let studio = makeTestSession(preferences: prefs)
        let jobs = studio.compute.jobs
        jobs.makeBookmark = { Data($0.path.utf8) }
        jobs.resolveBookmark = { _ in folder }
        let endpoint = try #require(URL(string: "https://compute-render-cancel.invalid"))
        let pending = #"{"queue_running":[],"queue_pending":[[1,"rendering",{},{},[]]]}"#
        var replies = [CockpitComfyTestProtocol.Reply("{}"), .init(pending)]
        if !checkRecordedTake { replies.insert(.init(#"{"prompt_id":"rendering"}"#), at: 0) }
        let wire = CockpitComfyTestProtocol.session(replies: replies)
        defer { wire.invalidateAndCancel() }
        let cockpit = H3CockpitRun(project: folder, preferences: prefs, session: wire)
        studio.cockpit = cockpit
        cockpit.server = endpoint.absoluteString
        let id = try cockpit.queueRender()
        let receiptURL = folder.appending(path: ".conceptstudio/cockpit/latest.json")
        if checkRecordedTake {
            try jobs.dispatch(id, podID: nil, external: endpoint, ceiling: nil, spend: nil)
            try jobs.update(id, state: .submitted, remoteID: "rendering")
            try AtomicFile.write(
                JSONEncoder().encode(CockpitReceipt(takeID: id, promptID: "rendering", server: endpoint)),
                to: receiptURL
            )
            #expect(URLProtocol.registerClass(ExternalRenderTestProtocol.self))
            try studio.checkComputeJob(#require(jobs.records.first))
        } else {
            try studio.runWaitingComputeJob(#require(jobs.records.first))
        }
        defer { if checkRecordedTake { URLProtocol.unregisterClass(ExternalRenderTestProtocol.self) } }
        try #require(await eventually(within: 5) {
            CockpitComfyTestProtocol.script.withLock { $0.requests.last?.url?.path() == "/queue" }
        })
        // A subsequent poll exhausts the scripted replies, bounding even a broken cancellation.
        if checkRecordedTake {
            await studio.leaveComputerRunning()
        } else {
            studio.cancel()
            await studio.task?.value
        }
        #expect(!studio.busy)
        let receipt = try JSONDecoder().decode(CockpitReceipt.self, from: Data(contentsOf: receiptURL))
        #expect(receipt.takeID == id && receipt.promptID == "rendering" && receipt.server == endpoint)
        #expect(jobs.records.first?.state == .submitted)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.last?.url?.path() } == "/queue")
    }
}
