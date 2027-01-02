@testable import ConceptStudio
import Foundation

@MainActor
extension ComputeJobList {
    /// A dispatched take that its pod already accepted. Without `promptID`, the pod's answer was lost.
    @discardableResult
    func recordSubmission(
        of take: TakeRecord, as promptID: String?, at endpoint: URL, in project: ProductionProject, sceneID: String
    ) throws -> TakeRecord {
        var sent = try project.attempt(take, sceneID: sceneID)
        sent.execution.server = endpoint
        sent.execution.submittedAt = Date()
        sent.execution.promptID = promptID
        sent.execution.state = promptID == nil ? .unknown : .submitted
        try project.saveTake(sent, sceneID: sceneID)
        try update(take.id, state: sent.execution.state, remoteID: promptID)
        return sent
    }
}
