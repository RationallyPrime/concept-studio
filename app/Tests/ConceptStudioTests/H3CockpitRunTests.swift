import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
extension CockpitComfyClientTests {
    @Test func interruptedTakeResumesInItsProjectWithoutAnotherSubmission() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let graphURL = folder.appending(path: "workflow.json")
        let fixture = H3CockpitGraphTests().graphFixture()
        try AtomicFile.write(JSONValue.object(fixture).pythonDumpsData(), to: graphURL)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let disconnected = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"take-1"}"#), .init("{}", status: 502),
        ])
        defer { disconnected.invalidateAndCancel() }
        let run = H3CockpitRun(project: folder, preferences: prefs, session: disconnected, graphURL: graphURL)
        run.server = "https://comfy.invalid"
        run.inputs?.scene = "A departing train."
        run.render()
        run.render()
        try await waitForCockpit(run)
        #expect(run.promptID == "take-1")
        #expect(run.problem.contains("502"))
        let sent = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(sent.map(\.httpMethod) == ["POST", "GET"])
        let body = try JSONValue(parsing: #require(sent.first?.httpBody)).objectValue
        #expect(body?["prompt"]?.objectValue?["127"]?.objectValue?["inputs"]?.objectValue?["scene"]?.stringValue
            == "A departing train.")

        let bytes = Data([0, 0, 0, 24, 102, 116, 121, 112])
        let output = #"{"filename":"final.mp4","type":"output","subfolder":"run"}"#
        let reconnected = CockpitComfyTestProtocol.session(replies: [
            .init(
                #"{"take-1":{"outputs":{"86":{"images":[\#(output)]}}}}"#
            ),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: bytes),
        ])
        defer { reconnected.invalidateAndCancel() }
        let reopened = H3CockpitRun(project: folder, preferences: prefs, session: reconnected, graphURL: graphURL)
        reopened.server = "https://different.invalid"
        reopened.resume()
        #expect(!reopened.working && reopened.hasPending)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
        reopened.server = run.server
        reopened.resume()
        try await waitForCockpit(reopened)
        #expect(!reopened.hasPending && reopened.problem.isEmpty)
        let movie = try #require(reopened.movie)
        #expect(movie.deletingLastPathComponent() == folder.appending(
            path: "renders/cockpit",
            directoryHint: .isDirectory
        ))
        #expect(try Data(contentsOf: movie) == bytes)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["GET", "GET"])
    }

    @Test func reopeningDuringSubmissionTracksTheSameTake() async throws {
        let project = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        let graphURL = project.appending(path: "workflow.json")
        try AtomicFile.write(JSONValue.object(H3CockpitGraphTests().graphFixture()).pythonDumpsData(), to: graphURL)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"take-2"}"#), .init("{}", status: 502),
        ])
        defer { session.invalidateAndCancel() }
        let original = H3CockpitRun(project: project, preferences: prefs, session: session, graphURL: graphURL)
        original.server = "https://comfy.invalid"
        original.render()
        original.detach()
        let reopened = H3CockpitRun(project: project, preferences: prefs, session: session, graphURL: graphURL)
        #expect(reopened.hasPending && reopened.promptID == nil)
        reopened.render()
        try await waitForCockpit(original)
        reopened.resume()
        try await waitForCockpit(reopened)
        #expect(reopened.promptID == "take-2")
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["POST", "GET"])
    }

    private func waitForCockpit(_ run: H3CockpitRun) async throws {
        let clock = ContinuousClock()
        let timeout = clock.now + .seconds(5)
        while run.working, clock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!run.working)
    }
}
