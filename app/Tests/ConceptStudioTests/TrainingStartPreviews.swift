@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

/// The start of training outside the demo: the question, the stop time before renting, and where pictures go.
extension PreviewRenderTests {
    @Test func renderTrainingStart() async throws {
        let preferences = IsolatedDefaults()
        var project = try await captionedUploadProject()
        for index in project.images.indices {
            project.images[index].caption = "NORA7, a geometric figure."
        }
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: project.directory)
        }
        let output = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_OUTPUT"]
                ?? "/tmp/conceptstudio-offscreen-previews",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let session = makeTestSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(["huggingface": "fixture-hub"])
        )
        let transport = UnreachableAgentTransport(agentAvailable: true)
        let gpu = makeWorkspace(transport, preferences.defaults)
        try gpu.configure(runpodKey: "synthetic-key", hubToken: "fixture-hub", imageName: "")
        session.gpu = gpu
        session.project = project
        gpu.projectFolder = project.directory
        gpu.offers = [
            GPUOffer(
                gpuID: CockpitRentalWire.proGPU, name: "RTX PRO 6000", memory: 96, price: 2.69, maxCount: 4,
                dataCenters: [.init(id: "EU-IS-1", availability: "HIGH")]
            ),
        ]
        var captures: [[String: String]] = []
        func show(_ name: String, _ view: some View, height: CGFloat) async throws {
            try await capture(
                name, view: ScrollView { view.padding(24) }, output: output, filter: [], captures: &captures,
                renderSizes: [("page", CGSize(width: 900, height: height))]
            )
        }
        func pods() -> GPUJourneyView {
            GPUJourneyView(session: session, step: .pods)
        }
        try await show("training-question", pods().pods, height: 1100)
        // A list already in hand, so the captioning screen asks no provider for one.
        session.providerModelChoices[session.providerModelCacheKey(for: session.endpointKind)] = []
        try await capture(
            "training-captioning", view: CaptioningView(session: session).padding(24), output: output, filter: [],
            captures: &captures, renderSizes: [("page", CGSize(width: 1100, height: 800))]
        )
        let film = try #require(gpu.modelTable.uses.first)
        session.chooseAdapterUse(film)
        gpu.selectAvailableOffer()
        try await show("training-rental", pods().pods, height: 1500)
        gpu.budget = 2
        try await show("training-rental-low-limit", pods().pods, height: 1500)
        gpu.budget = 10
        gpu.datasetMedia = TrainingMedia(pictures: 4, clipFrames: [124, 243])
        gpu.datasetContainsVideo = true
        try await show("training-rental-clips", pods().pods, height: 1500)
        gpu.datasetContainsVideo = false
        try await capture(
            "training-publish", view: PublishView(session: session).padding(24), output: output, filter: [],
            captures: &captures,
            renderSizes: [("page", CGSize(width: 900, height: 900))]
        )
        gpu.pickTrainingModel(ungatedModel)
        await gpu.refreshOffers()
        gpu.selectAvailableOffer()
        await gpu.rent()
        gpu.monitorTask?.cancel()
        try await show("training-running", pods().pods, height: 1500)
        try await show(
            "training-plan", GPUJourneyView(session: session, step: .training).training, height: 1500
        )
        #expect(captures.count == 16)
    }
}
