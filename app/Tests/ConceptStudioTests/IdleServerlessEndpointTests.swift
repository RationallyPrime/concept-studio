import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct IdleServerlessEndpointTests {
    private let image = "ghcr.io/rationallyprime/concept-studio-refpack-serverless:test"

    /// RunPod sets the maximum to 0 after 14 days without a request.
    @Test(arguments: [0, 1])
    func anIdleEndpointIsWokenBeforeUse(maximum: Int) async throws {
        let saved = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: image)
        let path = "api.runpod.io/v2/serverless/ep1"
        let wire = RunPodWire([
            "GET " + path: (200, #"{"id": "ep1", "workers": {"min": 0, "max": \#(maximum), "idleTimeout": 5}}"#),
            "PATCH " + path: (200, #"{"id": "ep1"}"#),
        ])
        #expect(try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(saved, image: image) == saved)
        let requests = await wire.requests
        #expect(requests.map(\.method) == (maximum == 0 ? ["GET", "PATCH"] : ["GET"]))
        if maximum == 0 { #expect(requests.last?.body == ["workers": .object(["max": .int(1)])]) }
    }

    @Test func anEndpointThatCannotBeWokenStopsTheJob() async throws {
        let saved = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: image)
        let wire = RunPodWire([
            "GET api.runpod.io/v2/serverless/ep1": (200, #"{"id": "ep1", "workers": {"max": 0}}"#),
            "PATCH api.runpod.io/v2/serverless/ep1": (400, #"{"detail": "Worker quota reached."}"#),
        ])
        let error = await #expect(throws: StudioError.self) {
            try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(saved, image: image)
        }
        #expect(error?.localizedDescription.contains("Worker quota reached.") == true)
    }
}
