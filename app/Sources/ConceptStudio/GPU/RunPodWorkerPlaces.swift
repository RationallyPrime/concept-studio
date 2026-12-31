import ConceptCore
import Foundation

/// RunPod limits the sum of every queue's maximum workers, not the number of queues. Studio keeps one queue
/// for each kind of job, so an account can fill up. An idle queue at zero keeps its settings and its ID, and
/// Studio wakes it when a job needs it.
extension RunPodServerless {
    struct Queue: Equatable {
        let id: String
        let name: String
        let maximumWorkers: Int
    }

    struct NoWorkerPlace: LocalizedError, Equatable {
        let limit: Int

        var errorDescription: String? {
            "All \(limit) worker places on your RunPod account are taken. Studio can lend one from its own idle "
                + "queues, but none is idle now. Nothing was sent. Wait for a running job to finish, or lower "
                + "Max Workers on another queue at RunPod. RunPod can also raise the limit for your account."
        }
    }

    /// Nil when the account has no limit.
    func workerLimit() async throws -> Int? {
        let reply = try await call(control.appendingPathComponent("account/limits"))
        guard let workers = try JSONValue(parsing: reply.body).objectValue?["serverlessWorkers"]?.objectValue,
              let limit = workers["limit"] else {
            throw StudioError.message("RunPod did not return the worker limit.")
        }
        return limit.intValue
    }

    /// Every queue on the account, including the ones Studio did not make. They all count toward the limit.
    func queues() async throws -> [Queue] {
        var found = [Queue]()
        var cursor: String?
        repeat {
            var url = control.appendingPathComponent("serverless")
            if let cursor { url.append(queryItems: [URLQueryItem(name: "cursor", value: cursor)]) }
            let page = try await JSONValue(parsing: call(url).body).objectValue
            guard let rows = page?["endpoints"]?.arrayValue else {
                throw StudioError.message("RunPod did not return the list of queues.")
            }
            found += rows.compactMap { row in
                guard let row = row.objectValue, let id = row["id"]?.stringValue else { return nil }
                return Queue(
                    id: id, name: row["name"]?.stringValue ?? "",
                    maximumWorkers: row["workers"]?.objectValue?["max"]?.intValue ?? 0
                )
            }
            let next = page?["pagination"]?.objectValue
            let following = next?["hasNextPage"] == .bool(true) ? next?["nextCursor"]?.stringValue : nil
            guard following == nil || following != cursor else { break }
            cursor = following
        } while cursor != nil
        return found
    }

    /// False unless RunPod says that nothing is queued and nothing is running.
    func hasNoWork(_ queue: String) async throws -> Bool {
        let reply = try await call(invoke.appendingPathComponent("\(queue)/health"))
        let jobs = try JSONValue(parsing: reply.body).objectValue?["jobs"]?.objectValue
        return jobs?["inQueue"]?.intValue == 0 && jobs?["inProgress"]?.intValue == 0
    }

    func setMaximumWorkers(_ count: Int, on queue: String) async throws {
        _ = try await call(
            control.appendingPathComponent("serverless/\(queue)"), method: "PATCH",
            body: ["workers": .object(["max": .int(count)])]
        )
    }

    /// Makes room for one more worker. `idle` holds only queues Studio made, least recently used first.
    /// Returns whether it took a place from another queue. An account whose limit cannot be read is left
    /// to RunPod's own answer.
    func freeWorkerPlace(for target: String?, idle: ([Queue]) async -> [Queue]) async throws -> Bool {
        let limit: Int, live: [Queue]
        do {
            guard let allowed = try await workerLimit() else { return false }
            limit = allowed
            live = try await queues()
        } catch {
            try Task.checkCancellation()
            return false
        }
        let used = live.filter { $0.id != target }.reduce(0) { $0 + $1.maximumWorkers }
        var short = used + 1 - limit
        guard short > 0 else { return false }

        // Find enough idle queues before changing any of them.
        let candidates = await idle(live.filter { $0.id != target && $0.maximumWorkers > 0 })
        var found = 0
        for queue in candidates where found < short {
            if await (try? hasNoWork(queue.id)) == true { found += queue.maximumWorkers }
        }
        try Task.checkCancellation()
        guard found >= short else { throw NoWorkerPlace(limit: limit) }
        for queue in candidates where short > 0 {
            guard await (try? hasNoWork(queue.id)) == true else { continue }
            try await setMaximumWorkers(0, on: queue.id)
            // Another Mac may have sent a job between the two calls. Give the place back rather than strand it.
            guard await (try? hasNoWork(queue.id)) == true else {
                try await setMaximumWorkers(queue.maximumWorkers, on: queue.id)
                continue
            }
            short -= queue.maximumWorkers
        }
        guard short <= 0 else { throw NoWorkerPlace(limit: limit) }
        return true
    }
}

/// A queue Studio made and remembers under the RunPod key that was connected at the time.
private struct SavedQueue {
    let prefix: String
    let account: String
    let rest: String
    let endpoint: RunPodServerless.Endpoint

    init?(key: String, data: Any) {
        guard let match = key.wholeMatch(of: /(ConceptStudio\.(?:render|refpackEndpoint)\.)([0-9a-f]{16})(.*)/),
              let data = data as? Data,
              let endpoint = try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: data) else { return nil }
        prefix = String(match.1)
        account = String(match.2)
        rest = String(match.3)
        self.endpoint = endpoint
    }

    func key(account: String) -> String {
        prefix + account + rest
    }
}

extension GPUWorkspace {
    private static let queueUseKey = "ConceptStudio.queueLastUsed"

    private var savedQueues: [SavedQueue] {
        preferences.dictionaryRepresentation().compactMap { SavedQueue(key: $0.key, data: $0.value) }
    }

    /// The only way to a queue: makes or wakes it, finds it a worker place, remembers it and keeps the place
    /// until `releaseQueue`. Two preparations take turns, so neither can take the place the other just found.
    func readyQueue(
        _ client: RunPodServerless, key: String, image: String
    ) async throws -> RunPodServerless.Endpoint {
        let account = runpodKeyFingerprint
        if let route = client.render { try await requireLicence(for: route) }
        while readyingQueue {
            try await Task.sleep(for: .milliseconds(100))
        }
        readyingQueue = true
        defer { readyingQueue = false }
        if preferences.data(forKey: key) == nil { try? await rememberQueues(client) }
        try Task.checkCancellation()
        guard account == runpodKeyFingerprint else { throw Self.changedAccount }
        let saved = preferences.data(forKey: key)
            .flatMap { try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: $0) }
        var ready = client
        ready.makeRoom = { [weak self] target in
            guard let self else { throw CancellationError() }
            return try await client.freeWorkerPlace(for: target) { await self.idleQueues(among: $0) }
        }
        let endpoint = try await ready.ensureEndpoint(saved, image: image)
        // Remember it even if the account changed meanwhile, so the queue is never made twice.
        if endpoint != saved { try preferences.set(JSONEncoder().encode(endpoint), forKey: key) }
        guard account == runpodKeyFingerprint else { throw Self.changedAccount }
        heldQueues[endpoint.endpointID, default: 0] += 1
        markQueueUsed(endpoint.endpointID)
        return endpoint
    }

    func releaseQueue(_ endpoint: RunPodServerless.Endpoint) {
        let holds = (heldQueues[endpoint.endpointID] ?? 0) - 1
        heldQueues[endpoint.endpointID] = holds > 0 ? holds : nil
        markQueueUsed(endpoint.endpointID)
    }

    static var changedAccount: StudioError {
        .message("The RunPod account changed. Review the operation again.")
    }

    /// A new key for the same account keeps its queues: RunPod lists them for any key of that account.
    func rememberQueues(_ client: RunPodServerless? = nil) async throws {
        guard let provider = provider as? RunPodProvider else { return }
        let account = runpodKeyFingerprint
        let uses = queueUses
        let others = savedQueues.filter { $0.account != account }
            .sorted { (uses[$0.endpoint.endpointID] ?? 0) > (uses[$1.endpoint.endpointID] ?? 0) }
        guard !others.isEmpty else { return }
        let client = client ?? RunPodServerless(key: provider.key, transport: provider.transport)
        let live = try await Set(client.queues().map(\.id))
        guard account == runpodKeyFingerprint else { return }
        for queue in others where live.contains(queue.endpoint.endpointID) {
            let key = queue.key(account: account)
            guard preferences.data(forKey: key) == nil else { continue }
            try preferences.set(JSONEncoder().encode(queue.endpoint), forKey: key)
        }
    }

    /// Studio's own queues with no job this Mac knows of, least recently used first.
    private func idleQueues(among live: [RunPodServerless.Queue]) -> [RunPodServerless.Queue] {
        let own = Set(savedQueues.map(\.endpoint.endpointID))
        let working = Set((compute?.jobs.records ?? []).filter {
            $0.state.occupiesGPU || $0.awaitsAutomaticCollection
        }.compactMap { $0.externalEndpoint?.lastPathComponent })
        let uses = queueUses
        return live.filter {
            own.contains($0.id) && $0.name.hasPrefix("concept-studio-")
                && heldQueues[$0.id] == nil && !working.contains($0.id)
        }.sorted { (uses[$0.id] ?? 0) < (uses[$1.id] ?? 0) }
    }

    /// Queues made before this was recorded fall back to the jobs in Compute.
    private var queueUses: [String: Double] {
        var uses = preferences.dictionary(forKey: Self.queueUseKey) as? [String: Double] ?? [:]
        for job in compute?.jobs.records ?? [] {
            guard let id = job.externalEndpoint?.lastPathComponent,
                  let date = job.finishedAt ?? job.startedAt else { continue }
            uses[id] = max(uses[id] ?? 0, date.timeIntervalSince1970)
        }
        return uses
    }

    private func markQueueUsed(_ id: String) {
        var uses = preferences.dictionary(forKey: Self.queueUseKey) as? [String: Double] ?? [:]
        uses[id] = Date().timeIntervalSince1970
        preferences.set(uses, forKey: Self.queueUseKey)
    }
}
