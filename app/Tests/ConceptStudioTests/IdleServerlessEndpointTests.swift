import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

private actor WakingQueue: HTTPTransport {
    private(set) var sent = 0
    private let refusals: Int

    init(refusals: Int) {
        self.refusals = refusals
    }

    func send(_: URLRequest) async throws -> HTTPResponse {
        sent += 1
        let accepted = sent > refusals
        return HTTPResponse(status: accepted ? 200 : 409, body: Data((accepted ? #"{"id":"job"}"# : "{}").utf8))
    }
}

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

    /// A queue that was just woken turns the first jobs away.
    @Test func aWakingQueueGetsTheJobOnceItAcceptsIt() async throws {
        let wire = WakingQueue(refusals: 2)
        var client = RunPodServerless(key: "key", transport: wire, render: .fl2va)
        client.settling = .zero
        let job = try await client.submit([:], to: .init(endpointID: "ep", templateID: "tpl", image: image))
        #expect(job == "job")
        #expect(await wire.sent == 3)
    }

    /// Queues from earlier builds stopped every take after 15 minutes.
    @Test func anOlderQueueGetsTheLongerLimitOnlyWhenIdle() async throws {
        let route = ServerlessRenderRoute.ref2va
        let saved = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: image)
        var environment = route.environment
        environment["RENDER_TIMEOUT_SECONDS"] = .string("820")
        let config: JSONObject = ["id": .string("ep1"), "timeout": .int(900_000), "env": .object(environment)]
        for waiting in [0, 1] {
            let wire = RunPodWire([
                "GET api.runpod.io/v2/serverless/ep1": (200, JSONValue.object(config).pythonDumps()),
                "GET api.runpod.ai/v2/ep1/health": (
                    200, #"{"jobs":{"inQueue":\#(waiting),"inProgress":0},"workers":{"running":0}}"#
                ),
                "PATCH api.runpod.io/v2/serverless/ep1": (200, "{}"),
                "PATCH api.runpod.io/v2/templates/tpl1": (200, "{}"),
            ])
            let client = RunPodServerless(key: "k", transport: wire, render: route)
            _ = try await client.ensureEndpoint(saved, image: image)
            let changes = await wire.requests.filter { $0.method == "PATCH" }
            #expect(changes.count == (waiting == 0 ? 2 : 0))
            if waiting == 0 {
                #expect(changes[0].body?["timeout"] == .int(Int(route.queueTimeout * 1000)))
                #expect(changes[1].body?["env"] == .object(route.environment))
            }
        }
    }

    /// The slowest recorded take of its size ran 3,985 seconds.
    @Test func aLongTakeMayFinish() {
        let limit = H3VideoVariant.renderLimit(frames: 1093, canvas: .init(width: 640, height: 1152), steps: 30)
        #expect(limit > 3985 && limit <= H3VideoVariant.longestRender)
        #expect(H3VideoVariant.renderLimit(frames: 124, canvas: .init(width: 896, height: 512), steps: 30) == 900)
    }
}
