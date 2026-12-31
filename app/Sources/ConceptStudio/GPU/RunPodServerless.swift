import ConceptCore
import Foundation

/// Queue endpoints on the user's own Runpod account (app/docs/SERVERLESS-PLAN.md).
///
/// The template goes through REST v2 and is linked, not copied, so a new worker image reaches the endpoint
/// with one template `PATCH`. The endpoint itself is created over GraphQL (`saveEndpoint`), the only API
/// that attaches a cached Hugging Face model; REST v2 has no `modelReferences`.
struct RunPodServerless {
    /// The worker image the app was released with (app/docs/SERVERLESS-RENDER.md). A
    /// development build can name another with `CONCEPT_STUDIO_REFPACK_WORKER_IMAGE`.
    static let releasedWorkerImage: String? =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:refpack-serverless-20261215-b39840a2f7"
            + "@sha256:a59774692e5fceb6346583b7a2a46ad18e1c5463ddb8b11408005564a0b6fce7"
    static let name = "concept-studio-refpack"
    /// The two H3 VAE files, alone in a public repo, so Runpod can cache them for the endpoint.
    static let vaeRepo = "RationallyPrime/MiniMax-H3-VAE"
    /// The commit the VAE files were uploaded in; the worker looks them up offline by it.
    static let vaeRevision = "435c0e192d36bd689a311f55bfb9092197d4e7bb"
    /// Measured 2026-12-11: a 6-picture pack peaks at 6 GB and a 10 s clip at 13 GB, so any 24 GB card is
    /// plenty. The cheapest pool goes first: 24 GB Ampere at $0.75/h, then the 4090 at $1.34/h, then 48 GB.
    /// The L4 is left out of the Ampere pool: it built a 10 s clip 2.6× slower than a 4090, which ate most of
    /// the price gap. The worker's torch is CUDA 13.
    static let gpuPools = "AMPERE_24,-NVIDIA L4,ADA_24,ADA_48_PRO"
    static let minCudaVersion = "13.0"
    /// The hung-job guard: a build that runs past this is stopped by Runpod.
    static let executionTimeout: TimeInterval = 10 * 60
    /// Runpod caps a job request near 10 MB; base64 makes media a third larger.
    static let maxRequestBytes = 9 * 1024 * 1024

    struct Endpoint: Codable, Equatable {
        let endpointID: String
        let templateID: String
        var image: String
    }

    enum JobState: String {
        case queued = "IN_QUEUE", running = "IN_PROGRESS", completed = "COMPLETED"
        case failed = "FAILED", cancelled = "CANCELLED", timedOut = "TIMED_OUT"
        case unknown

        /// Reading a stream consumes its items, even if the provider just added a new status.
        init(response: JSONObject?) throws {
            guard let raw = response?["status"]?.stringValue, !raw.isEmpty else {
                throw StudioError.message("RunPod omitted the job status.")
            }
            self = JobState(rawValue: raw) ?? .unknown
        }
    }

    struct Job: Equatable {
        let state: JobState
        let output: JSONValue?
        let error: String?
        var delayMilliseconds: Int?
        var executionMilliseconds: Int?

        var isTerminal: Bool {
            [.completed, .failed, .timedOut, .cancelled].contains(state)
        }

        func executionCost(hourlyRate: Double?) -> Double? {
            guard isTerminal,
                  let milliseconds = executionMilliseconds, milliseconds >= 0,
                  let hourlyRate, hourlyRate > 0 else { return nil }
            return hourlyRate * Double(milliseconds) / 3_600_000
        }
    }

    let key: String
    let transport: any HTTPTransport
    var render: ServerlessRenderRoute?
    /// Whether this job's worker downloads anything with the person's Hugging Face token.
    var readsHub = false
    /// Called before a queue is made or woken, with the ID of the one to wake. Returns whether another queue
    /// gave up its worker place for it (RunPodWorkerPlaces.swift).
    var makeRoom: @Sendable (_ waking: String?) async throws -> Bool = { _ in false }
    /// RunPod may take a moment to count a freed place.
    var settling = Duration.seconds(5)
    let control = URL(string: "https://api.runpod.io/v2")!
    private let graphql = URL(string: "https://api.runpod.io/graphql")!
    let invoke = URL(string: "https://api.runpod.ai/v2")!

    // MARK: Endpoint lifecycle

    /// The saved endpoint when it still exists, with its template on `image`; otherwise a new one.
    func ensureEndpoint(_ saved: Endpoint?, image: String) async throws -> Endpoint {
        if var saved, let config = try await configuration(of: saved.endpointID) {
            if let render, render == .h3Encoder || render == .h3Renderer {
                guard let existing = try await existingNativeQueue(render, image: image),
                      existing.endpointID == saved.endpointID else {
                    throw StudioError.message("Check the saved RunPod queue and model before rendering.")
                }
                return existing
            }
            try await wake(saved.endpointID, config)
            var changes = await tokenChange(saved.endpointID, config)
            if saved.image != image { changes["image"] = .string(image) }
            try await updateTemplate(saved.templateID, changes)
            saved.image = image
            return saved
        }
        if let render, render.isNative, let existing = try await existingNativeQueue(render, image: image) {
            return existing
        }
        let freed = try await makeRoom(nil)
        if let saved { try? await remove(templateOnly: saved) }
        let templateID = try await createTemplate(image: image)
        do {
            return try await Endpoint(
                endpointID: createEndpoint(templateID: templateID, afterFreeing: freed),
                templateID: templateID,
                image: image
            )
        } catch {
            _ = try? await call(control.appendingPathComponent("templates/\(templateID)"), method: "DELETE")
            throw error
        }
    }

    /// Another Mac may already have provisioned the account. Never take ownership of a namesake
    /// unless its private template and cached revision are the exact production pins.
    private func existingNativeQueue(_ route: ServerlessRenderRoute, image: String) async throws -> Endpoint? {
        let query = """
        query { myself { endpoints { id name templateId modelReferences template { id imageName isPublic } } } }
        """
        let reply = try await call(graphql, method: "POST", body: ["query": .string(query)])
        let root = try JSONValue(parsing: reply.body).objectValue
        guard root?["errors"] == nil,
              let rows = root?["data"]?.objectValue?["myself"]?.objectValue?["endpoints"]?.arrayValue else {
            throw StudioError.message("Could not check existing RunPod queues.")
        }
        let matches = rows.compactMap(\.objectValue).filter { $0["name"] == .string(route.name) }
        guard let row = matches.first else { return nil }
        guard matches.count == 1, let id = row["id"]?.stringValue, !id.isEmpty,
              let templateID = row["templateId"]?.stringValue, !templateID.isEmpty,
              let template = row["template"]?.objectValue, template["id"] == .string(templateID),
              template["imageName"] == .string(image), template["isPublic"] == .bool(false),
              row["modelReferences"] == .array([.string(route.reference)]) else {
            throw StudioError.message("Check the existing \(route.title) queue and cached model on RunPod.")
        }
        let endpoint = Endpoint(endpointID: id, templateID: templateID, image: image)
        if let config = try await configuration(of: id) {
            try await wake(id, config)
            try await updateTemplate(templateID, tokenChange(id, config))
        }
        try await verifyRenderEndpoint(endpoint, route: route)
        return endpoint
    }

    /// Deletes the endpoint and then its template; Runpod refuses to delete a template an endpoint uses.
    func remove(_ endpoint: Endpoint) async throws {
        _ = try await call(
            control.appendingPathComponent("serverless/\(endpoint.endpointID)"),
            method: "DELETE",
            accepting: [404]
        )
        try await remove(templateOnly: endpoint)
    }

    /// Runpod keeps a deleted endpoint's template for up to 90 minutes (400 "still held"); an idle template
    /// costs nothing, so it is left for the user's console rather than failing the removal.
    private func remove(templateOnly endpoint: Endpoint) async throws {
        _ = try await call(
            control.appendingPathComponent("templates/\(endpoint.templateID)"),
            method: "DELETE",
            accepting: [400, 404]
        )
    }

    private func createTemplate(image: String) async throws -> String {
        let name = render?.name ?? Self.name
        var body: JSONObject = [
            "name": .string("\(name)-\(UUID().uuidString.prefix(8).lowercased())"),
            "image": .string(image),
            "serverless": .bool(true),
            "disk": .int(60),
            "env": .object(render?.environment(readsHub: readsHub) ?? [
                "H3_VAE_REPO": .string(Self.vaeRepo),
                "H3_VAE_REVISION": .string(Self.vaeRevision),
            ]),
        ]
        if render?.usesStudioLocations == true {
            body["public"] = .bool(false)
            body["startSsh"] = .bool(false)
            body["startJupyter"] = .bool(false)
            body["ports"] = .array([])
        }
        let reply = try await call(control.appendingPathComponent("templates"), method: "POST", body: body)
        guard let id = try JSONValue(parsing: reply.body).objectValue?["id"]?.stringValue else {
            throw StudioError.message("Runpod created the worker template but returned no ID.")
        }
        return id
    }

    private func createEndpoint(templateID: String, afterFreeing freed: Bool) async throws -> String {
        let query = """
        mutation SaveEndpoint($input: EndpointInput!) { saveEndpoint(input: $input) { id } }
        """
        let reference = render?.reference ?? "https://huggingface.co/\(Self.vaeRepo):\(Self.vaeRevision)"
        var input: JSONObject = [
            "name": .string(render?.name ?? Self.name),
            "templateId": .string(templateID),
            "gpuIds": .string(render?.pool ?? Self.gpuPools),
            "gpuCount": .int(1),
            "workersMin": .int(0),
            "workersMax": .int(1),
            "idleTimeout": .int(5),
            "scalerType": .string("QUEUE_DELAY"),
            "scalerValue": .int(4),
            "executionTimeoutMs": .int(Int(executionLimit * 1000)),
            "minCudaVersion": .string(Self.minCudaVersion),
            "flashBootType": .string("FLASHBOOT"),
            "modelReferences": .array([.string(reference)]),
        ]
        if render?.usesStudioLocations == true {
            input["locations"] = .string(NativeH3Shot.locations.joined(separator: ","))
        }
        let body: JSONObject = ["query": .string(query), "variables": .object(["input": .object(input)])]
        var root = try await JSONValue(parsing: call(graphql, method: "POST", body: body).body).objectValue
        for _ in 0 ..< (freed ? Self.settlingAttempts : 0) where root?["errors"]?.arrayValue?.isEmpty == false {
            try await Task.sleep(for: settling)
            root = try await JSONValue(parsing: call(graphql, method: "POST", body: body).body).objectValue
        }
        if let message = root?["errors"]?.arrayValue?.first?.objectValue?["message"]?.stringValue {
            throw StudioError.message("Runpod refused the worker endpoint: \(message)")
        }
        guard let id = root?["data"]?.objectValue?["saveEndpoint"]?.objectValue?["id"]?.stringValue else {
            throw StudioError.message("Runpod created the worker endpoint but returned no ID.")
        }
        return id
    }

    /// Nil when the endpoint was deleted.
    private func configuration(of endpointID: String) async throws -> JSONObject? {
        let reply = try await call(control.appendingPathComponent("serverless/\(endpointID)"), accepting: [404])
        return reply.status == 404 ? nil : try JSONValue(parsing: reply.body).objectValue ?? [:]
    }

    /// RunPod sets an endpoint's maximum workers to 0 after 14 days without a request. A job sent to it would
    /// wait in the queue until it expired.
    private func wake(_ endpointID: String, _ config: JSONObject) async throws {
        guard config["workers"]?.objectValue?["max"]?.intValue == 0 else { return }
        let freed = try await makeRoom(endpointID)
        for _ in 0 ..< (freed ? Self.settlingAttempts : 0) {
            do { return try await setMaximumWorkers(1, on: endpointID) } catch is StudioError {
                try await Task.sleep(for: settling)
            }
        }
        try await setMaximumWorkers(1, on: endpointID)
    }

    private static let settlingAttempts = 3

    /// A queue made for a take that needed no Hugging Face account gets the token's reference when a later
    /// take needs it. Without a token on this Mac the reference goes away, because Hugging Face refuses even
    /// open files to a worker that sends an old token. It stays while an earlier job may still need it.
    private func tokenChange(_ endpointID: String, _ config: JSONObject) async -> JSONObject {
        guard let render, (config["env"]?.objectValue?["HF_TOKEN"] != nil) != readsHub else { return [:] }
        if !readsHub { guard await (try? hasNoWork(endpointID)) == true else { return [:] } }
        return ["env": .object(render.environment(readsHub: readsHub))]
    }

    private func updateTemplate(_ templateID: String, _ changes: JSONObject) async throws {
        guard !changes.isEmpty else { return }
        _ = try await call(
            control.appendingPathComponent("templates/\(templateID)"), method: "PATCH", body: changes
        )
    }

    func verifyRenderEndpoint(
        _ endpoint: Endpoint, route: ServerlessRenderRoute, ltxImage: String? = ServerlessRenderRoute.ltxImage
    ) async throws {
        let image = try route.image(ltxImage: ltxImage)
        let reply = try await call(control.appendingPathComponent("serverless/\(endpoint.endpointID)"))
        let config = try JSONValue(parsing: reply.body).objectValue
        let workers = config?["workers"]?.objectValue
        let gpu = config?["gpu"]?.objectValue
        guard endpoint.image == image, config?["image"]?.stringValue == image,
              !route.isNative || config?["env"]?.objectValue?["H3_ROLE"] == route.environment["H3_ROLE"],
              !readsHub || config?["env"]?.objectValue?["HF_TOKEN"] == ServerlessRenderRoute.hubToken,
              route.environment.pairs.allSatisfy({ config?["env"]?.objectValue?[$0.key] == $0.value }),
              config?["timeout"]?.intValue == Int(route.timeout * 1000),
              workers?["min"]?.intValue == 0, workers?["max"]?.intValue == 1,
              workers?["idleTimeout"]?.intValue == 5, gpu?["count"]?.intValue == 1,
              gpu?["pools"]?.arrayValue == [.string(route.pool)],
              !route.usesStudioLocations ||
              Set(config?["dataCenterIds"]?.arrayValue?.compactMap(\.stringValue) ?? [])
              == Set(NativeH3Shot.locations) else {
            throw StudioError
                .message("The render endpoint settings changed. Check this queue in RunPod before rendering.")
        }
    }

    private func serverlessGPUs() async throws -> [JSONObject] {
        var url = control.appendingPathComponent("catalog/gpus")
        url.append(queryItems: [
            URLQueryItem(name: "include", value: "AVAILABILITY"),
            URLQueryItem(name: "product", value: "SERVERLESS"),
            URLQueryItem(name: "minCudaVersion", value: Self.minCudaVersion),
        ])
        let reply = try await call(url)
        let rows = try JSONValue(parsing: reply.body).objectValue?["gpus"]?.arrayValue ?? []
        return rows.compactMap(\.objectValue)
    }

    /// RefPack workers can use several differently priced pools. Never guess the one that ran.
    func buildRate(device: String) async throws -> Double? {
        try await serverlessGPUs().first { $0["id"]?.stringValue == device }?["price"]?.objectValue?["serverless"]?
            .doubleValue
    }

    func renderRate() async throws -> Double {
        guard let render else { throw StudioError.message("Choose the render worker before pricing the take.") }
        let prices = try await serverlessGPUs().filter {
            $0["pool"]?.stringValue == render.pool
        }.compactMap { $0["price"]?.objectValue?["serverless"]?.doubleValue }
        guard let price = prices.max(), price > 0, price <= render.maximumRate else {
            throw StudioError.message("Cannot confirm the \(render.title) rate within the approved price.")
        }
        return price
    }

    struct SubmissionRejected: LocalizedError {
        let detail: String
        var errorDescription: String? {
            "RunPod rejected the job request. " + detail
        }
    }

    // MARK: Jobs

    /// RunPod counts queueing AND execution against TTL. Include a minute for delivery.
    var executionLimit: TimeInterval {
        render?.timeout ?? Self.executionTimeout
    }

    var lifetime: TimeInterval {
        15 * 60 + executionLimit + 60
    }

    func submission(_ input: JSONObject) throws -> JSONObject {
        var body: JSONObject = ["input": .object(input)]
        if let mode = render?.solarMode {
            try mode.validate(input)
        } else if render == .reframe || render == .performance {
            guard let graph = input["graph"]?.objectValue, graph.pairs.count == 1,
                  graph["10"]?.objectValue?["class_type"] == .string("StudioReFrame"),
                  let fields = graph["10"]?.objectValue?["inputs"]?.objectValue,
                  (fields["audio"] != nil) == (render == .performance) else {
                throw SubmissionRejected(detail: "Review the repair and its selected media.")
            }
        } else if render == .h3Image {
            try H3ImageGraph.validateSubmission(input)
        } else if let render, render != .ltx25, let graph = input["graph"]?.objectValue {
            let native = H3CockpitGraph.Draft(graph).input("41", "unet_name") == .string(NativeH3Shot.checkpoint)
            guard native == render.isNative else {
                throw SubmissionRejected(detail: "The shot and render worker need the same model.")
            }
            try H3CockpitGraph.checkStockSampling(in: graph)
            if native {
                try NativeH3Shot.Speed.validateNativeSubmission(graph)
                guard (render == .h3Renderer) == (input["conditioning"] != nil),
                      render != .h3Encoder || input["conditioning_upload"] != nil,
                      render != .h3Renderer || input["conditioning_upload"] == nil else {
                    throw SubmissionRejected(detail: "Review the native worker and its prepared input.")
                }
            }
        }
        body["policy"] = .object([
            "executionTimeout": .int(Int(executionLimit * 1000)), "ttl": .int(Int(lifetime * 1000)),
        ])
        guard JSONValue.object(body).pythonDumpsData().count <= Self.maxRequestBytes else {
            throw StudioError.message("This job exceeds the queue request limit. Reduce the reference or guide media.")
        }
        return body
    }

    func submit(_ input: JSONObject, to endpoint: Endpoint) async throws -> String {
        let body: JSONObject
        do { body = try submission(input) } catch { throw SubmissionRejected(detail: error.localizedDescription) }
        let reply = try await call(
            invoke.appendingPathComponent("\(endpoint.endpointID)/run"), method: "POST", body: body
        )
        guard let id = try JSONValue(parsing: reply.body).objectValue?["id"]?.stringValue, !id.isEmpty else {
            throw StudioError.message("RunPod returned no job ID. Check the queue before submitting again.")
        }
        return id
    }

    func status(of job: String, on endpoint: Endpoint, expiry: Date? = nil) async throws -> Job {
        try await statusIfPresent(of: job, on: endpoint, allowMissing: expiry.map { $0 <= Date() } == true)
            ?? Job(
                state: .failed,
                output: nil,
                error: "The job expired and RunPod no longer has it. Charges may apply."
            )
    }

    func statusIfPresent(of job: String, on endpoint: Endpoint, allowMissing: Bool = true) async throws -> Job? {
        let reply = try await call(
            invoke.appendingPathComponent("\(endpoint.endpointID)/status/\(job)"),
            accepting: allowMissing ? [404] : []
        )
        guard reply.status != 404 else { return nil }
        let root = try JSONValue(parsing: reply.body).objectValue
        let state = try JobState(response: root)
        let error = root?["error"]?.stringValue ?? root?["output"]?.objectValue?["error"]?.stringValue
        return Job(
            state: state,
            output: root?["output"],
            error: error,
            delayMilliseconds: root?["delayTime"]?.intValue,
            executionMilliseconds: root?["executionTime"]?.intValue
        )
    }

    /// The items the worker streamed since the last read, and the job's state.
    func stream(of job: String, on endpoint: Endpoint) async throws -> (state: JobState, items: [JSONValue]) {
        let reply = try await call(invoke.appendingPathComponent("\(endpoint.endpointID)/stream/\(job)"))
        let root = try JSONValue(parsing: reply.body).objectValue
        let state = try JobState(response: root)
        let items = root?["stream"]?.arrayValue?.compactMap { $0.objectValue?["output"] } ?? []
        return (state, items)
    }

    /// A missing job is not confirmation. Consult its status against the original submission expiry.
    @discardableResult func cancel(_ job: String, on endpoint: Endpoint) async throws -> Bool {
        try await call(
            invoke.appendingPathComponent("\(endpoint.endpointID)/cancel/\(job)"),
            method: "POST", accepting: [404]
        ).status != 404
    }

    // MARK: Transport

    func call(
        _ url: URL, method: String = "GET", body: JSONObject? = nil, accepting accepted: Set<Int> = []
    ) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = JSONValue.object(body).pythonDumpsData()
        }
        let response = try await transport.refusingRedirects().send(request)
        guard (200 ..< 300).contains(response.status) || accepted.contains(response.status) else {
            let problem = try? JSONValue(parsing: response.body).objectValue
            if body?["input"]?.objectValue?["conditioning_upload"] != nil {
                let detail = "Private render submission returned HTTP \(response.status)."
                if (400 ..< 500).contains(response.status), response.status != 408 {
                    throw SubmissionRejected(detail: detail)
                }
                throw StudioError.message(detail)
            }
            let detail = problem?["detail"]?.stringValue ?? problem?["message"]?.stringValue
                ?? problem?["error"]?.stringValue ?? "HTTP \(response.status)"
            if url.lastPathComponent == "run", (400 ..< 500).contains(response.status),
               response.status != 408 {
                throw SubmissionRejected(detail: detail)
            }
            throw StudioError.message("Runpod serverless: \(detail)")
        }
        return response
    }
}
