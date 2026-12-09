import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ComputePresentationTests {
    @Test func freshServiceReportIdentifiesWorkAndStaleReportBecomesUnknown() throws {
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date(timeIntervalSince1970: 1000)
        let session = StudioSession(preferences: defaults, secrets: MemorySecretStore())
        session.gpu = makeWorkspace(GPUTransport(), defaults, billingDate: { now })
        let gpu = session.gpu
        let pod = RentedPod(id: "fixture", status: "RUNNING", cost: 2, gpu: .init(count: 1))
        gpu.pod = pod
        gpu.saved = SavedPod(pod: pod, started: now, hourlyRate: 2, budget: 5, trainer: "aitoolkit", runID: "")
        #expect(session.compute.presentation(at: now).state == .preparing)
        gpu.updateServiceState([AgentService(name: "upscale-media", state: "running", groupAlive: true)])
        let running = session.compute.presentation(at: now)
        #expect(running.state == .running && running.detail == GPUWorkspace.serviceTitles["upscale-media"])
        let stale = session.compute.presentation(at: now.addingTimeInterval(60))
        #expect(stale.state == .unknown && stale.agentAt == now && stale.rate == 2)
        gpu.saved?.stopAwaitingReadback = true
        #expect(session.compute.presentation(at: now).state == .unknown)
        gpu.isStopping = true
        #expect(session.compute.presentation(at: now.addingTimeInterval(60)).state == .stopping)
        gpu.isStopping = false
        gpu.pod = RentedPod(id: pod.id, status: "EXITED", cost: 2, gpu: pod.gpu)
        #expect(session.compute.presentation(at: now).state == .stopped)
    }

    @Test func monitorForAnotherAdapterHasNoLiveCurveOrModel() throws {
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = StudioSession(preferences: defaults, secrets: MemorySecretStore())
        let gpu = makeWorkspace(GPUTransport(), defaults)
        session.gpu = gpu
        let origin = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let selected = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var job = ComputeJob(kind: .training, origin: origin, state: .running)
        job.remoteID = "other-run"
        job.podID = "active"
        session.compute.jobs.restore([job])
        gpu.pod = RentedPod(id: "active", status: "RUNNING", cost: 1, gpu: .init(count: 1))
        gpu.runID = "other-run"
        gpu.points = [.init(step: 40, loss: 0.7)]
        gpu.result = .init(
            runID: "other-run",
            outputRepo: "",
            destination: .download,
            volumeID: "disk",
            state: .pending
        )
        gpu.projectFolder = selected
        #expect(gpu.monitoredRunID == nil && gpu.monitoredResult == nil && gpu.monitoredPoints.isEmpty)
        #expect(gpu.curveDisplay == .noRun)
    }

    @Test func explicitSavedRunSelectionCannotDisplayTheLiveRunsCurveOrResult() throws {
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = makeWorkspace(GPUTransport(), defaults)
        let saved = TrainingResult(
            runID: "older",
            outputRepo: "",
            destination: .download,
            volumeID: "disk",
            state: .pending
        )
        workspace.runHistory = [TrainingRun(
            runID: "older", trainer: "aitoolkit", datasetRepo: "fixture/images", datasetContainsVideo: false,
            paramsJSON: JSONValue.object([:]).pythonDumpsData(), volumeID: saved.volumeID,
            startedAt: Date(), updatedAt: Date(), result: saved, points: [.init(step: 20, loss: 0.1)],
            podSpendAtStart: 0
        )]
        workspace.runID = "live"
        workspace.selectedHistoryRunID = "older"
        workspace.points = [.init(step: 100, loss: 0.5)]
        #expect(workspace.monitoredPoints == workspace.runHistory[0].points)
        #expect(workspace.monitoredResult == saved)
        #expect(!workspace.monitoringCurrentRun)
    }
}
