import ConceptCore
import Foundation

/// Keep the queue receipt with the project. Losing the Mac connection must not enqueue another take.
struct CockpitReceipt: Codable {
    let takeID: UUID
    var promptID: String?
    let server: URL
    var movieExtension: String?
    var outputExtensions: [String]?
    var stage: H3CockpitGraph.Stage?
    var telemetryRoute: TelemetryRoute?
    var attemptedAt: Date?
    var validating: Bool?
    var notify: Bool?
    var chime: Bool?
    var summary: String?
    var submissionWarning: String?
    var imageDigest: String?
    var componentVersions: [String: String]?

    @MainActor static func attempt(
        _ id: UUID, at server: URL, stage: H3CockpitGraph.Stage, prompt: JSONObject, lease: ManagedRenderLease?
    ) -> Self {
        let graph = H3CockpitGraph.Draft(prompt)
        return Self(
            takeID: id, server: server, stage: stage,
            telemetryRoute: H3CockpitRun.telemetryRoute(stage: stage, prompt: prompt), attemptedAt: Date(),
            validating: graph.input("15", "validate_only")?.boolValue,
            notify: graph.input("87", "browser_notification")?.boolValue,
            chime: graph.input("87", "sound")?.boolValue,
            imageDigest: lease?.imageDigest, componentVersions: lease?.componentVersions
        )
    }

    static func fileURL(in project: URL) -> URL {
        project.appendingPathComponent(".conceptstudio/cockpit/latest.json")
    }

    static func read(in project: URL) throws -> Self? {
        let url = fileURL(in: project)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    var isPending: Bool {
        movieExtension == nil && outputExtensions == nil
    }
}

extension H3CockpitRun {
    func clearUnsubmittedReceipt(for id: UUID) throws -> Bool {
        if let saved = try readReceipt() {
            guard saved.takeID == id else { return true }
            guard saved.isPending, saved.promptID == nil else { return false }
        }
        try removeReceipt()
        status = ""
        return true
    }

    func waitForRender() async throws {
        if let task {
            await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        }
        if !problem.isEmpty { throw StudioError.message(problem) }
    }

    func captureRender(
        _ queued: ComputeJob?,
        at server: URL,
        inputs: H3CockpitGraph.Inputs,
        graph: H3CockpitGraph
    ) throws -> (H3CockpitGraph.Stage, JSONObject) {
        let frozen = queued ?? computeJobs?.records.first { job in
            guard case .render = job.request else { return false }
            return job.originPath == project.standardizedFileURL.path && job.state == .waiting
        }
        if case let .render(data, capturedStage, external, profileGPU) = frozen?.request {
            guard (external.map { $0 == server } ?? (managedRental?.readyForManagedRender(server) == true)),
                  let prompt = try JSONValue(parsing: data).objectValue else {
                throw StudioError.message("Use this take's original Comfy endpoint and saved graph.")
            }
            var draft = try H3CockpitGraph.Draft(H3CockpitGraph.validatedRender(prompt))
            let selector = H3CockpitFieldAddress(node: "50", input: "profile")
            if external == nil, let gpu = managedRental?.renderLease?.gpuID, gpu != profileGPU,
               let profile = CockpitPodInventory.profile(for: gpu),
               let savedProfile = draft.value(selector)?.stringValue, savedProfile != profile {
                var memory: H3CockpitGraph.Overrides = [selector: .string(profile)]
                for (key, value) in connectedDefaults(at: selector, choice: profile)?.pairs ?? [] {
                    memory[.init(node: selector.node, input: "\(selector.input).\(key)")] = value
                }
                try graph.apply(memory, to: &draft)
            }
            return (capturedStage, draft.nodes)
        }
        return try (stage, graph.prompt(for: inputs, stage: stage, branches: branches, overrides: overrides))
    }

    @discardableResult
    func queueRender() throws -> UUID {
        let waiting = computeJobs?.records.first { job in
            guard case .render = job.request else { return false }
            return job.originPath == project.standardizedFileURL.path && job.state == .waiting
        }
        var job = waiting ?? ComputeJob(kind: .render, origin: project)
        if job.request == nil {
            guard let graph, let inputs else { throw StudioError.message("Prepare this Cockpit graph first.") }
            let prompt = try graph.prompt(for: inputs, stage: stage, branches: branches, overrides: overrides)
            let endpoint = URL(string: server)
            let external = endpoint.flatMap { url in
                !server.isEmpty && managedRental?.managedPodID(at: url) == nil &&
                    managedRental?.waitsForPod(at: server) != true ? url : nil
            }
            guard renderBudget.isFinite,
                  renderBudget > 0 else { throw StudioError.message("Enter a positive take budget.") }
            job.budget = renderBudget
            let profileGPU = endpoint.flatMap { url in
                managedRental?.readyForManagedRender(url) == true ? managedRental?.renderLease?.gpuID : nil
            }
            job.request = .render(
                graph: JSONValue.object(prompt).pythonDumpsData(), stage: stage, external: external,
                profileGPU: profileGPU
            )
            job.detail = stage.title
        }
        try computeJobs?.enqueue(job, in: project)
        return job.id
    }

    func admitRender(_ id: UUID, at server: URL, totalCeiling: Double? = nil) throws {
        guard let computeJobs else { return }
        let isManaged = managedRental?.managedPodID(at: server) != nil
        if (isManaged && managedRental?.readyForManagedRender(server) != true)
            || managedRental?.waitsForPod(at: server.absoluteString) == true {
            throw StudioError.message("Wait for Compute to confirm that the H3 pod is ready.")
        }
        let managed = isManaged ? managedRental?.renderLease : nil
        let job = computeJobs.records.first { $0.id == id }
        let cap = managed.map { lease in
            min(
                lease.cap, totalCeiling ?? .infinity,
                lease.spent + (job?.budget ?? renderBudget)
            )
        }
        try computeJobs.dispatch(
            id,
            podID: managed?.id,
            external: managed == nil ? server : nil,
            ceiling: cap,
            spend: managed?.spent
        )
    }

    func prepareRender(_ id: UUID, at server: URL) async throws {
        guard let compute = managedRental?.compute, let pod = compute.combinedRenderPod,
              managedRental?.managedPodID(at: server) == pod.pod.id else { return }
        try await compute.prepareCombinedRender(jobID: id, podID: pod.pod.id)
    }

    func approveRender(_ id: UUID, at server: URL) async throws {
        guard let job = computeJobs?.records.first(where: { $0.id == id }), let podID = job.podID else { return }
        if let compute = managedRental?.compute, compute.combinedRenderPod?.pod.id == podID {
            guard managedRental?.readyForManagedRender(server) == true else {
                throw StudioError.message("Restore the approved render lease in Compute.")
            }
            try await compute.approveCombinedRender(jobID: id, podID: podID)
            return
        }
        guard let managedRental, managedRental.readyForManagedRender(server), managedRental.receipt?.id == podID,
              let cap = job.ceiling else { throw StudioError.message("The approved H3 pod changed.") }
        guard try await managedRental.idleForSwap() else {
            throw StudioError.message("The H3 queue is still working on an earlier prompt.")
        }
        try await managedRental.approveJob(id: id, stopAtUSD: cap)
        guard managedRental.readyForManagedRender(server), managedRental.receipt?.id == podID else {
            throw StudioError.message("The approved H3 pod changed.")
        }
    }

    func failUnsubmittedRender(_ id: UUID, error: Error) throws {
        // A failed service transition already returned this unsubmitted take to its queue position.
        guard computeJobs?.records.first(where: { $0.id == id })?.state != .waiting else { return }
        try updateRender(id, .failed, detail: error.localizedDescription)
    }

    func updateRender(_ id: UUID, _ state: ComputeJob.State, promptID: String? = nil, detail: String = "") throws {
        let job = computeJobs?.records.first { $0.id == id }
        let lease = managedRental?.renderLease
        let spend: Double? = if lease?.imageDigest != nil {
            managedRental?.compute?.gpu.observedProductionSpend(for: job)
        } else {
            job?.podID != nil && job?.podID == lease?.id ? lease?.spent : nil
        }
        try computeJobs?.update(id, state: state, remoteID: promptID, detail: detail, spend: spend)
    }
}

extension H3CockpitGraph {
    static func validatedRender(_ prompt: JSONObject) throws -> JSONObject {
        if prompt[Stage.gptImageOnly.outputNodeID] != nil,
           value(at: .init(node: "15", input: "validate_only"), in: prompt)?.boolValue == true {
            throw StudioError
                .message("Turn off GPT Image before validating video stages. Generating a plate can incur a charge.")
        }
        return prompt
    }
}

extension CockpitPodRental {
    /// The port is part of RunPod's proxy hostname. Aliases of the same managed origin
    /// (case, a final slash, explicit HTTPS port) still require its spending authorization.
    func managedPodID(at server: URL) -> String? {
        let records = compute?.store.records
        let leases = [records?.active].compactMap(\.self) + (records?.retained ?? []) + (records?.recovery ?? [])
        let ids = leases.compactMap { lease -> String? in
            switch lease {
            case let .training(saved), let .parked(saved): saved.pod.id
            case let .render(receipt): receipt.id
            case let .discovered(recovered): recovered.pod.id
            }
        } + [receipt?.id].compactMap(\.self)
        let host = server.host()?.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return ids.first { id in
            let expected = RunPodProvider.proxyURL(podID: id, port: CockpitPodInventory.port)
            return expected.host()?.lowercased() == host
        }
    }

    func readyForManagedRender(_ server: URL) -> Bool {
        guard let lease = renderLease, let id = managedPodID(at: server), id == lease.id else { return false }
        return server.scheme?.lowercased() == "https" && (server.port ?? 443) == (lease.endpoint.port ?? 443)
            && !stopRequested
    }
}
