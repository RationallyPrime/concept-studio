import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// Only RunPod Serverless and read-only Hub requests exist in this wire. A pod request fails.
actor FittingQueueWire: HTTPTransport {
    enum Fault {
        case pause(AsyncStream<Void>.Continuation)
        case cancelDuringDelivery(AsyncGate, AsyncGate, AsyncGate)
        case lostID(Int), disconnect(Int), reject(Int), corrupt, rate, changedImage
    }

    private let movies: [[JSONValue]]
    private let route: ServerlessRenderRoute
    private var fault: Fault?
    private(set) var submissions: [Data] = []
    private(set) var cancellations: [String] = []
    private var delivered = Set<String>()

    init(movies: [[JSONValue]], route: ServerlessRenderRoute = .ref2va) {
        self.route = route
        self.movies = movies
    }

    func setFault(_ fault: Fault?) {
        self.fault = fault
    }

    private func ok(_ fields: JSONObject) -> HTTPResponse {
        HTTPResponse(status: 200, body: JSONValue.object(fields).pythonDumpsData())
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/whoami-v2") {
            return ok(["auth": .object(["accessToken": .object(["role": .string("read")])])])
        }
        if request.httpMethod == "HEAD" {
            #expect(path == "/\(route.repo)/resolve/\(route.revision)/inventory.json")
            return ok([:])
        }
        if path.hasSuffix("/account/limits") { return ok(["serverlessWorkers": .object(["limit": .null])]) }
        if path.hasSuffix("/account/secrets") { return ok(["secrets": .array([])]) }
        if path.hasSuffix("/catalog/gpus") {
            var rate = 2.5
            if case .rate = fault { rate = 3.0 }
            return ok(["gpus": .array([.object([
                "pool": .string(route.pool), "price": .object(["serverless": .double(rate)]),
            ])])])
        }
        if path.hasSuffix("/templates") { return ok(["id": .string("exam-template")]) }
        if path.hasSuffix("/graphql") {
            let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
            let input = body?["variables"]?.objectValue?["input"]?.objectValue
            #expect(input?["modelReferences"] == .array([.string(route.reference)]))
            return ok(["data": .object(["saveEndpoint": .object(["id": .string("exam-queue")])])])
        }
        if path.hasSuffix("/serverless/exam-queue") {
            var image = try route.image()
            if case .changedImage = fault { image = "changed" }
            return ok([
                "image": .string(image), "env": .object(route.environment(readsHub: true)),
                "timeout": .int(Int(route.queueTimeout * 1000)),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "gpu": .object(["count": .int(1), "pools": .array([.string(route.pool)])]),
            ])
        }
        return try await ticket(request, path: path)
    }

    private func ticket(_ request: URLRequest, path: String) async throws -> HTTPResponse {
        if path.hasSuffix("/exam-queue/run") {
            let index = submissions.count
            if case let .reject(i) = fault, i == index {
                return HTTPResponse(status: 400, body: Data())
            }
            try submissions.append(#require(request.httpBody))
            if case let .lostID(i) = fault, i == index { throw URLError(.networkConnectionLost) }
            return ok(["id": .string("ticket-\(index)")])
        }
        let id = request.url?.lastPathComponent ?? ""
        if path.contains("/cancel/") {
            if case let .cancelDuringDelivery(_, movie, reply) = fault {
                await movie.open()
                await reply.wait()
                return HTTPResponse(status: 404, body: Data())
            }
            cancellations.append(id)
            return ok(["status": .string("IN_PROGRESS")])
        }
        if path.contains("/status/") {
            return ok([
                "status": .string(cancellations.contains(id) ? "CANCELLED" : "COMPLETED"),
                "executionTime": .int(7200),
            ])
        }
        if path.contains("/stream/"), let index = Int(id.dropFirst(7)) {
            if case let .cancelDuringDelivery(streaming, movie, _) = fault {
                await streaming.open()
                await movie.wait()
            }
            if case let .pause(entered) = fault {
                entered.yield(())
                let waiting = AsyncStream<Void>.makeStream()
                var events = waiting.stream.makeAsyncIterator()
                _ = await events.next()
                try Task.checkCancellation()
            }
            if case let .disconnect(i) = fault, i == index { throw URLError(.networkConnectionLost) }
            if cancellations.contains(id) { return ok(["status": .string("CANCELLED")]) }
            var stream: [JSONValue] = []
            if delivered.insert(id).inserted {
                var content = movies[index % movies.count]
                if case .corrupt = fault { content.removeFirst() }
                stream = content.map { .object(["output": $0]) }
            }
            return ok(["status": .string("COMPLETED"), "stream": .array(stream)])
        }
        Issue.record("Unexpected network route during fitting exam: \(path)")
        throw URLError(.unsupportedURL)
    }
}

@MainActor
extension FittingExamTests {
    @MainActor struct QueueFixture {
        let session: StudioSession
        let backend: FittingQueueWire
        let preferences: IsolatedDefaults

        func reopen(_ project: URL) -> StudioSession {
            FittingExamTests.openQueue(project: project, preferences: preferences, backend: backend)
        }

        func cleanup() {
            preferences.remove()
        }
    }

    static func openQueue(
        project: URL, preferences: IsolatedDefaults, backend: FittingQueueWire
    ) -> StudioSession {
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(),
            computeURL: project.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { data in
            let path = try #require(String(data: data, encoding: .utf8))
            return URL(fileURLWithPath: path)
        }
        session.gpu.provider = RunPodProvider(key: "fixture-fitting", transport: backend)
        return session
    }

    static func makeQueue(project: URL) throws -> QueueFixture {
        let preferences = IsolatedDefaults()
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/clip-124.mp4")
        let clip = try Data(contentsOf: file)
        // A second valid file with a harmless MP4 free box. The blind tally rejects duplicate bytes.
        let other = clip + Data([0, 0, 0, 8, 102, 114, 101, 101])
        let api = RunPodServerlessTests()
        let backend = FittingQueueWire(movies: [api.movieStream(clip), api.movieStream(other)])
        let session = openQueue(project: project, preferences: preferences, backend: backend)
        return QueueFixture(session: session, backend: backend, preferences: preferences)
    }

    static func checkSubmission(_ body: Data, in project: URL, arm: FittingExam.Arm) throws {
        let filename = "fitting-\(arm.rawValue).json"
        let folder = ProcessInfo.processInfo.environment["CONCEPT_STUDIO_FITTING_FIXTURES"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? project
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(filename)
        try body.write(to: file, options: .atomic)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", """
        import base64, hashlib, json, sys
        from pathlib import Path
        import render_serverless as worker
        template = json.loads(Path('../../app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json').read_text())
        payload = json.loads(Path(sys.argv[1]).read_bytes())['input']
        graph = payload['graph']
        assert worker.check_graph(graph, template).name == graph['41']['inputs']['unet_name']
        assert worker.inputs_for(graph).keys() == payload['assets'].keys()
        for name, entry in payload['assets'].items():
            assert entry['sha256'] == hashlib.sha256(base64.b64decode(entry['data'])).hexdigest()
            assert Path(name).stem == entry['sha256']
        """, file.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}

@MainActor
extension FittingQueueWire {
    func stopDuringDelivery(
        _ session: StudioSession, submit: @escaping @MainActor () async throws -> Void
    ) async throws {
        let streaming = AsyncGate(), movie = AsyncGate(), reply = AsyncGate()
        await setFault(.cancelDuringDelivery(streaming, movie, reply))
        let send = Task { try await submit() }
        let jobs = session.compute.jobs
        Task { _ = await send.result; await streaming.open() }
        await streaming.wait()
        let ready = jobs.records.first?.canRequestHubStop == true
        if !ready { await movie.open() }
        try #require(ready)
        let id = try #require(jobs.records.first?.id)
        let stop = Task { try await session.requestHubStop(id) }
        await #expect(throws: CancellationError.self) { try await send.value }
        await reply.open()
        _ = try? await stop.value
        #expect(jobs.records.map(\.state) == [.done])
        #expect(await submissions.count == 1)
    }
}
