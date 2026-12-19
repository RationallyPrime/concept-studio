@testable import ConceptStudio
import Foundation
import Testing

/// Terminal shows the same render costs as Studio, from receipts alone.
@MainActor struct ProductionSpendCommandTests {
    private func spend(_ folder: URL) async throws -> (report: [String: Any], lines: [[String: Any]], text: String) {
        let text = try await ProductionCommand.run(["spend", folder.path])
        let report = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        return try (report, #require(report["lines"] as? [[String: Any]]), text)
    }

    @Test func oneServerlessJobIsOneChargeHoweverOftenItsTakeIsPlacedOrRecorded() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let endpoint = try #require(URL(string: "https://api.runpod.ai/v2/private-id"))
        func price(_ id: UUID, _ amount: Double?, job: String) throws -> TakeRecord {
            var take = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: id)
            take.cost.gpuCost = amount
            take.cost.serverlessExecutionMS = 120_000
            take.execution.server = endpoint
            take.execution.promptID = job
            try f.project.saveTake(take, sceneID: f.sceneID)
            return take
        }
        let chosen = try price(f.chosen, 0.25, job: "job-a")
        _ = try price(f.unused, 0.1, job: "job-b")

        var result = try await spend(root)
        #expect(result.lines.count == 2)
        #expect(result.report["knownEstimate"] as? Double == 0.35)
        #expect(result.report["perChosenTake"] as? Double == 0.35)
        #expect(result.report["incomplete"] as? Bool == false)
        let placed = result.lines.filter { $0["chosen"] as? Bool == true }
        #expect(placed.count == 1 && placed.first?["estimatedCost"] as? Double == 0.25)
        #expect(placed.first?["shotID"] as? String == f.shotID && placed.first?["operation"] as? String == "Take")
        #expect(!result.text.contains("private-id") && !result.text.contains("job-a"))
        #expect(!result.text.contains(root.path))

        // A second receipt for the same remote job must not be charged again.
        var again = TakeRecord(
            takeID: UUID(), shotID: f.shotID, sceneRevision: 1, request: chosen.request, inputs: []
        )
        again.execution = chosen.execution
        again.cost = chosen.cost
        try f.project.saveTake(again, sceneID: f.sceneID)
        result = try await spend(root)
        #expect(result.lines.count == 2 && result.report["knownEstimate"] as? Double == 0.35)

        // A failed retry whose cost was never measured is listed as unknown and ends the per-take figure.
        var failed = TakeRecord(
            takeID: UUID(), shotID: f.shotID, sceneRevision: 1, request: chosen.request, inputs: []
        )
        failed.execution.state = .failed
        failed.execution.server = endpoint
        failed.execution.promptID = "job-c"
        failed.origin = "replay"
        try f.project.saveTake(failed, sceneID: f.sceneID)
        result = try await spend(root)
        #expect(result.lines.count == 3 && result.report["knownEstimate"] as? Double == 0.35)
        #expect(result.report["perChosenTake"] == nil)
        let retry = try #require(result.lines.first { $0["operation"] as? String == "Retry" })
        #expect(retry["estimatedCost"] == nil && retry["state"] as? String == "failed")
    }

    @Test func inspectionShowsTheLimitsApprovedForADedicatedRental() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        var take = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.chosen)
        take.cost.approvedHourlyRate = 1.99
        take.cost.appliedJobCap = 0.5
        take.cost.authorizedCeiling = 4
        try f.project.saveTake(take, sceneID: f.sceneID)
        let text = try await ProductionCommand.run(["inspect", root.path])
        let project = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let scene = try #require((project["scenes"] as? [[String: Any]])?.first)
        let takes = try #require((scene["shots"] as? [[String: Any]])?.first?["takes"] as? [[String: Any]])
        let limited = try #require(takes.first { $0["id"] as? String == f.chosen.uuidString })
        #expect(limited["approvedHourlyRate"] as? Double == 1.99)
        #expect(limited["appliedJobCap"] as? Double == 0.5 && limited["authorizedCeiling"] as? Double == 4)
        let other = try #require(takes.first { $0["id"] as? String == f.unused.uuidString })
        #expect(other["authorizedCeiling"] == nil && other["appliedJobCap"] == nil)
    }
}
