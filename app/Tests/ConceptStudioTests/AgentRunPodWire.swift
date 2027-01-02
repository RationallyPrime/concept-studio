import ConceptCore
@testable import ConceptStudio
import Foundation

/// RunPod and Hugging Face for an AI app's jobs on one Serverless queue. Each job delivers `movie`.
actor AgentRunPodWire: HTTPTransport {
    private let pool: String
    private let image: String
    private let timeout: Int
    private let movie: [JSONValue]
    private let executionMS: Int
    private var environment: JSONObject = [:]
    private var held = false
    /// The movie of the last job, until someone has read it. RunPod gives each page of a stream once.
    private var delivery: [JSONValue] = []
    private(set) var runs = 0

    init(route: ServerlessRenderRoute, movie: [JSONValue], executionMS: Int) throws {
        (pool, image, timeout) = try (route.pool, route.image(), Int(route.timeout * 1000))
        (self.movie, self.executionMS) = (movie, executionMS)
    }

    /// Keeps the next job running until `release`.
    func hold() {
        held = true
    }

    func release() {
        held = false
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url!.path
        func reply(_ value: JSONValue) -> HTTPResponse {
            HTTPResponse(status: 200, body: value.pythonDumpsData())
        }
        if request.url?.host == "huggingface.co" { return HTTPResponse(status: 200, body: Data()) }
        if let body = try request.httpBody.map({ try JSONValue(parsing: $0).objectValue }),
           let sent = body?["env"]?.objectValue { environment = sent }
        switch path.split(separator: "/").last {
        case "gpus":
            return reply(.object(["gpus": .array([.object([
                "id": .string("card"), "pool": .string(pool), "memory": .int(96),
                "price": .object(["serverless": .double(2.5)]),
            ])])]))
        case "secrets": return reply(.object(["secrets": .array([])]))
        case "templates": return reply(.object(["id": .string("template")]))
        case "graphql":
            return reply(.object(["data": .object(["saveEndpoint": .object(["id": .string("queue")])])]))
        case "health":
            return reply(.object(["jobs": .object(["inQueue": .int(0), "inProgress": .int(0)])]))
        case "queue":
            return reply(.object([
                "image": .string(image), "env": .object(environment), "timeout": .int(timeout),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "gpu": .object(["count": .int(1), "pools": .array([.string(pool)])]),
            ]))
        case "run":
            runs += 1
            delivery = movie
            return reply(.object(["id": .string("job-\(runs)")]))
        default: break
        }
        if path.contains("/stream/") {
            while held {
                try await Task.sleep(for: .milliseconds(10))
            }
            defer { delivery = [] }
            return reply(.object([
                "status": .string("COMPLETED"), "stream": .array(delivery.map { .object(["output": $0]) }),
            ]))
        }
        if path.contains("/status/") {
            return reply(.object(["status": .string("COMPLETED"), "executionTime": .int(executionMS)]))
        }
        return reply(.object([:]))
    }
}
