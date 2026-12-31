import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// An account with a worker limit. It refuses a queue that would pass the limit, as RunPod does.
private actor AccountWire: HTTPTransport {
    struct Queue {
        var name = "concept-studio-render"
        var workers = 1
        var work = 0
        /// Work that another Mac sends while this one lowers the queue.
        var arrives = 0
    }

    var queues: [String: Queue]
    let limit: String
    private(set) var changes = [String]()
    private(set) var mostWorkers = 0

    init(limit: String = "3", _ queues: [String: Queue]) {
        self.limit = limit
        self.queues = queues
    }

    private var total: Int {
        queues.values.reduce(0) { $0 + $1.workers }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url!.path, id = request.url!.lastPathComponent
        let body = try request.httpBody.map { try JSONValue(parsing: $0).objectValue ?? [:] } ?? [:]
        func reply(_ text: String, _ status: Int = 200) -> HTTPResponse {
            HTTPResponse(status: status, body: Data(text.utf8))
        }
        if path.hasSuffix("/account/limits") {
            return limit == "refused" ? reply("{}", 403) : reply(#"{"serverlessWorkers":{"limit":\#(limit)}}"#)
        }
        if id == "health" {
            let work = queues[path.split(separator: "/").dropLast().last.map(String.init)!]?.work ?? 0
            return reply(#"{"jobs":{"inQueue":\#(work),"inProgress":0}}"#)
        }
        if path.hasSuffix("/v2/serverless") {
            let rows = queues.sorted { $0.key < $1.key }.map {
                #"{"id":"\#($0.key)","name":"\#($0.value.name)","workers":{"min":0,"max":\#($0.value.workers)}}"#
            }
            // One row a page, so a queue on a later page still counts.
            let index = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "cursor" }?.value.flatMap(Int.init) ?? 0
            let more = index + 1 < rows.count
            return reply("""
            {"endpoints":[\(rows[index])],"pagination":{"hasNextPage":\(more),"nextCursor":"\(index + 1)"}}
            """)
        }
        if path.contains("/v2/serverless/") {
            guard let queue = queues[id] else { return reply("{}", 404) }
            if request.httpMethod == "PATCH" {
                let count = body["workers"]?.objectValue?["max"]?.intValue ?? 0
                guard total - queue.workers + count <= Int(limit) ?? 99 else {
                    return reply(#"{"detail":"quota"}"#, 400)
                }
                queues[id]?.workers = count
                if count == 0 { queues[id]?.work += queue.arrives }
                changes.append("\(id)=\(count)")
                mostWorkers = max(mostWorkers, total)
            }
            return reply(#"{"id":"\#(id)","workers":{"min":0,"max":\#(queues[id]!.workers)}}"#)
        }
        if path.hasSuffix("/templates") { return reply(#"{"id":"template"}"#) }
        if path.hasSuffix("/graphql") {
            guard total + 1 <= Int(limit) ?? 99 else { return reply(#"{"errors":[{"message":"quota"}]}"#) }
            queues["created"] = Queue()
            changes.append("created=1")
            mostWorkers = max(mostWorkers, total)
            return reply(#"{"data":{"saveEndpoint":{"id":"created"}}}"#)
        }
        return reply("{}")
    }
}

@MainActor @Suite("RunPod worker places")
struct RunPodWorkerPlacesTests {
    private let image = "ghcr.io/example/worker:test"

    private func key(_ gpu: GPUWorkspace, _ id: String) -> String {
        "ConceptStudio.render.\(gpu.runpodKeyFingerprint).\(id)"
    }

    /// `saved` lists Studio's own queues, least recently used first.
    private func workspace(_ wire: AccountWire, saved: [String]) throws -> GPUWorkspace {
        let gpu = makeIsolatedWorkspace(demoMode: false)
        gpu.provider = RunPodProvider(key: "rpa_fixture", transport: wire)
        for id in saved {
            let endpoint = RunPodServerless.Endpoint(endpointID: id, templateID: "t-" + id, image: image)
            try gpu.preferences.set(JSONEncoder().encode(endpoint), forKey: key(gpu, id))
        }
        gpu.preferences.set(
            Dictionary(uniqueKeysWithValues: saved.enumerated().map { ($1, Double($0)) }),
            forKey: "ConceptStudio.queueLastUsed"
        )
        return gpu
    }

    private func ready(_ gpu: GPUWorkspace, _ wire: AccountWire, _ id: String) async throws
        -> RunPodServerless.Endpoint {
        var client = RunPodServerless(key: "rpa_fixture", transport: wire)
        client.settling = .zero
        return try await gpu.readyQueue(client, key: key(gpu, id), image: image)
    }

    @Test func aFullAccountLendsThePlaceOfTheLeastRecentlyUsedIdleQueue() async throws {
        let wire = AccountWire([
            "busy": .init(work: 1), "old": .init(), "recent": .init(), "target": .init(workers: 0),
        ])
        let gpu = try workspace(wire, saved: ["busy", "old", "recent", "target"])
        _ = try await ready(gpu, wire, "target")
        #expect(await wire.changes == ["old=0", "target=1"])
        // The zeroed queue is still remembered, so its next job wakes it.
        #expect(gpu.preferences.data(forKey: key(gpu, "old")) != nil)
    }

    @Test func aNewQueueAlsoFindsAPlace() async throws {
        let wire = AccountWire(["a": .init(), "b": .init(), "c": .init()])
        let gpu = try workspace(wire, saved: ["a", "b", "c"])
        let endpoint = try await ready(gpu, wire, "new")
        #expect(endpoint.endpointID == "created")
        #expect(await wire.changes == ["a=0", "created=1"])
    }

    /// Someone else's queue can carry any name, even one of Studio's.
    @Test func foreignAndWorkingQueuesAreNeverTouched() async throws {
        let wire = AccountWire([
            "foreign": .init(name: "my-service"), "lookalike": .init(), "busy": .init(work: 1),
            "target": .init(workers: 0),
        ])
        let gpu = try workspace(wire, saved: ["busy", "target"])
        let error = await #expect(throws: RunPodServerless.NoWorkerPlace.self) {
            try await ready(gpu, wire, "target")
        }
        #expect(error?.localizedDescription.contains("All 3 worker places") == true)
        #expect(await wire.changes.isEmpty)
    }

    @Test func oneIdleQueueStaysUpWhenItWouldNotBeEnough() async throws {
        let wire = AccountWire(limit: "2", [
            "idle": .init(), "foreign": .init(name: "my-service", workers: 2), "target": .init(workers: 0),
        ])
        let gpu = try workspace(wire, saved: ["idle", "target"])
        await #expect(throws: RunPodServerless.NoWorkerPlace.self) { try await ready(gpu, wire, "target") }
        #expect(await wire.changes.isEmpty)
    }

    @Test func aQueueThatGetsAJobMeanwhileGetsItsPlaceBack() async throws {
        let wire = AccountWire([
            "raced": .init(arrives: 1), "idle": .init(), "other": .init(), "target": .init(workers: 0),
        ])
        let gpu = try workspace(wire, saved: ["raced", "idle", "other", "target"])
        _ = try await ready(gpu, wire, "target")
        #expect(await wire.changes == ["raced=0", "raced=1", "idle=0", "target=1"])
    }

    /// A native sequence uses the renderer and the text worker together.
    @Test func twoQueuesOfOneSequenceNeverTakeEachOthersPlace() async throws {
        let wire = AccountWire(limit: "2", [
            "a": .init(), "b": .init(), "renderer": .init(workers: 0), "encoder": .init(workers: 0),
        ])
        let gpu = try workspace(wire, saved: ["a", "b", "renderer", "encoder"])
        async let first = ready(gpu, wire, "renderer")
        async let second = ready(gpu, wire, "encoder")
        let held = try await [first, second]
        #expect(await wire.queues.filter { $0.value.workers == 1 }.keys.sorted() == ["encoder", "renderer"])
        #expect(await wire.mostWorkers == 2)
        await #expect(throws: RunPodServerless.NoWorkerPlace.self) { try await ready(gpu, wire, "a") }
        held.forEach(gpu.releaseQueue)
        _ = try await ready(gpu, wire, "a")
        #expect(await wire.queues["a"]?.workers == 1)
    }

    @Test(arguments: ["null", "refused"])
    func anUnlimitedOrUnreadableLimitChangesNoOtherQueue(limit: String) async throws {
        let wire = AccountWire(limit: limit, ["idle": .init(), "target": .init(workers: 0)])
        let gpu = try workspace(wire, saved: ["idle", "target"])
        _ = try await ready(gpu, wire, "target")
        #expect(await wire.changes == ["target=1"])
    }

    /// A new key for the same account lists the same queues. A key for another account does not.
    @Test func aNewKeyKeepsTheQueuesOfTheSameAccountOnly() async throws {
        let wire = AccountWire(["mine": .init()])
        let gpu = try workspace(wire, saved: ["mine", "elsewhere"])
        let before = key(gpu, "mine")
        gpu.provider = RunPodProvider(key: "rpa_replacement", transport: wire)
        try await gpu.rememberQueues()
        #expect(key(gpu, "mine") != before)
        let kept = try #require(gpu.preferences.data(forKey: key(gpu, "mine")))
        #expect(try JSONDecoder().decode(RunPodServerless.Endpoint.self, from: kept).endpointID == "mine")
        #expect(gpu.preferences.data(forKey: key(gpu, "elsewhere")) == nil)
    }
}
