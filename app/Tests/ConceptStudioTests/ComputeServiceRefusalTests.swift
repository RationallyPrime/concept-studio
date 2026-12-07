import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ComputeServiceRefusalTests {
    @Test func retrievingPriorCheckpointKeepsRefusedContinuationQueued() throws {
        let origin = temporaryTestDirectory("resume-result")
        var first = ComputeJob(kind: .training, origin: origin, state: .done)
        first.podID = "pod"
        first.remoteID = "trained"
        first.cost = 1
        var next = ComputeJob(kind: .training, origin: origin, state: .waiting)
        next.podID = first.podID
        next.remoteID = first.remoteID
        next.preparationFailure = "Trainer refused"
        let jobs = ComputeJobTests.withGrants(records: [first, next])
        let saved = TrainingResult(
            runID: "trained", outputRepo: "", destination: .download, volumeID: "disk",
            state: .saved(folder: origin.path)
        )
        try jobs.settleTraining(saved, podID: "pod", spend: 2.5)
        #expect(jobs.records == [first, next])
    }

    @Test func onlyConfirmedRefusalsReturnTheOriginalJobToTheQueue() async throws {
        let (preferences, _) = try temporaryPreferences()
        let (gpu, _, _) = try await rentWatchdogPod(.secure, watchdogPodKey: true, preferences: preferences)
        let pod = try #require(gpu.pod)
        let image = "ghcr.io/rationallyprime/concept-captioner-pod-production:test@sha256:" + String(
            repeating: "a",
            count: 64
        )
        gpu.productionTemplate = .init(templateID: "candidate", image: image, gpuID: "test")
        gpu.saved?.templateID = "candidate"
        gpu.verifiedPodImage = image
        #expect(gpu.isProductionLease)
        let service = "build-reference-asset"
        let cases = [
            (409, #"{"code":"gpu_busy","detail":{"service":"vllm"}}"#, true),
            (409, #"{"code":"gpu_busy","detail":{"service":"build-reference-asset"}}"#, false),
            (409, #"{"code":"already_running"}"#, false),
            (409, #"{"code":"watchdog_triggered","detail":{"run_id":"reference-1"}}"#, false),
            (422, #"{"code":"invalid_params","detail":[{"type":"run_state","loc":["run_id"]}]}"#, false),
            (500, #"{"code":"spawn_failed"}"#, true),
            (500, #"{"code":"internal"}"#, false),
            (502, #"{"code":"bad_gateway"}"#, false),
        ]
        for (status, body, refused) in cases {
            let jobs = ComputeJobTests.withGrants()
            gpu.computeJobs = jobs
            let folder = temporaryTestDirectory("refused-reference")
            var job = ComputeJob(kind: .referenceBuild, origin: folder)
            job.detail = "Frozen reference"
            job.remoteID = "reference-1"
            try jobs.enqueue(job, in: folder)
            try jobs.dispatch(job.id, podID: pod.id, ceiling: 2, spend: 0.1)
            let client = try PodAgentClient(
                baseURL: #require(URL(string: "https://pod.example.invalid")), token: "stub",
                transport: StartReply(status: status, body: Data(("{\"error\":" + body + "}").utf8))
            )
            await #expect(throws: (any Error).self) {
                try await gpu.startComputeService(service, agent: client, gpus: [0], params: [:], job: job.id)
            }
            let recorded = try #require(jobs.records.first)
            #expect(recorded.id == job.id && recorded.remoteID == job.remoteID && recorded.podID == pod.id)
            #expect(recorded.state == (refused ? .waiting : .unknown))
            #expect(recorded.ceiling == 2 && recorded.baseline == 0.1)
            if refused { #expect(recorded.detail == job.detail && recorded.preparationFailure != nil) }
        }
    }
}

private struct StartReply: HTTPTransport {
    let status: Int
    let body: Data
    func send(_: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(status: status, body: body)
    }
}
