import AppKit
@testable import ConceptStudio
import Testing

extension PreviewRenderTests {
    static let arrivalExampleCost = 0.18

    @Test func renderCompute() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let libraryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = StudioSession(
            preferences: prefs,
            secrets: MemorySecretStore(),
            adapterLibrary: AdapterLibrary(fileURL: libraryURL),
            computeURL: libraryURL.deletingLastPathComponent()
                .appendingPathComponent("compute-\(UUID().uuidString).json")
        )
        let gpu = Self.previewGPU(session)
        session.workspace = .compute
        gpu.updateServiceState([AgentService(
            name: "trainer-aitoolkit",
            state: "running",
            groupAlive: true,
            runID: "preview-run"
        )])
        let adapter = URL(fileURLWithPath: "/tmp/NORA7")
        var training = ComputeJob(kind: .training, origin: adapter, state: .running)
        training.podID = gpu.pod?.id
        training.remoteID = "preview-run"
        training.startedAt = gpu.saved?.started
        training.cost = gpu.elapsedCost
        var render = ComputeJob(kind: .render, origin: URL(fileURLWithPath: "/tmp/Arrival"), state: .done)
        render.startedAt = Date().addingTimeInterval(-4200)
        render.finishedAt = Date().addingTimeInterval(-3960)
        render.cost = Self.arrivalExampleCost
        session.compute.jobs.restore([training, render])
        let output = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_OUTPUT"]
                ?? "/tmp/conceptstudio-offscreen-previews",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let original = NSApplication.shared.appearance
        defer { NSApplication.shared.appearance = original }
        var captures: [[String: String]] = []
        try await capture(
            "compute",
            view: StudioRootView(session: session),
            output: output,
            filter: [],
            captures: &captures
        )
        #expect(captures.count == 4)
    }

    func captureIdleCompute(
        session: StudioSession, output: URL, filter: Set<String>, captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains("production-compute") else { return }
        let gpu = Self.previewGPU(session)
        gpu.watchdogStatus = try JSONDecoder().decode(PodWatchdogStatus.self, from: Data("""
        {"armed":true,"state":"armed","pod_id":"preview-training","idle_minutes":10,"idle_seconds":420}
        """.utf8))
        gpu.updateServiceState([])
        var completed = ComputeJob(kind: .render, origin: URL(fileURLWithPath: "/tmp/Arrival"), state: .done)
        completed.finishedAt = Date.now.addingTimeInterval(-240)
        completed.startedAt = completed.finishedAt?.addingTimeInterval(-360)
        completed.cost = 0.27
        let training = ComputeJob(kind: .training, origin: URL(fileURLWithPath: "/tmp/RUST COAT"), state: .planned)
        let render = ComputeJob(kind: .render, origin: URL(fileURLWithPath: completed.originPath), state: .waiting)
        session.compute.jobs.restore([render, training, completed])
        session.workspace = .compute
        try await capture(
            "production-compute",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures
        )
    }

    private static func previewGPU(_ session: StudioSession) -> GPUWorkspace {
        let gpu = makeWorkspace(GPUTransport(), session.preferences)
        gpu.provider = RunPodProvider(key: "preview-fixture-only", transport: GPUTransport())
        session.gpu = gpu
        session.gpuKeysLoadedFor = gpu
        let offer = GPUOffer(gpuID: "RTX PRO 6000", name: "RTX PRO 6000", memory: 96, price: 2.69, maxCount: 1)
        gpu.offers = [offer]
        gpu.idleMinutes = 10
        let pod = RentedPod(
            id: "preview-training",
            status: "RUNNING",
            cost: offer.price,
            gpu: .init(count: 1, id: offer.name)
        )
        gpu.pod = pod
        gpu.saved = SavedPod(
            pod: pod,
            started: Date().addingTimeInterval(-2800),
            hourlyRate: offer.price,
            budget: 5,
            trainer: "aitoolkit",
            runID: "preview-run",
            idleMinutes: 10
        )
        gpu.elapsedCost = 2.14
        return gpu
    }
}
