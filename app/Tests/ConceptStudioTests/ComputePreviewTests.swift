import AppKit
@testable import ConceptStudio
import Testing

extension PreviewRenderTests {
    @Test func renderCompute() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let libraryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = StudioSession(
            preferences: prefs,
            secrets: MemorySecretStore(),
            adapterLibrary: AdapterLibrary(fileURL: libraryURL)
        )
        let gpu = makeWorkspace(GPUTransport(), prefs)
        session.gpu = gpu
        session.gpuKeysLoadedFor = gpu
        session.workspace = .compute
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
        gpu.updateServiceState([AgentService(
            name: "trainer-aitoolkit",
            state: "running",
            groupAlive: true,
            runID: "preview-run"
        )])
        let adapter = URL(fileURLWithPath: "/tmp/NORA7")
        var training = ComputeJob(kind: .training, origin: adapter, state: .running)
        training.podID = pod.id
        training.remoteID = "preview-run"
        training.startedAt = gpu.saved?.started
        training.cost = gpu.elapsedCost
        let render = ComputeJob(kind: .render, origin: URL(fileURLWithPath: "/tmp/Arrival"), state: .waiting)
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
}
