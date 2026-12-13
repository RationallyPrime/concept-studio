import ConceptCore
import Foundation

extension TakeRenderer {
    func stagedGraph(for take: inout TakeRecord, rental: CockpitPodRental?) async throws -> JSONObject {
        var draft = try take.request.draft(forGPU: rental?.renderLease?.gpuID)
        var adapters: [JSONValue] = []
        for index in take.inputs.indices {
            try Task.checkCancellation()
            let input = take.inputs[index]
            guard let file = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: project.directory)
            else { throw StudioError.message("Restore the retained bytes for " + input.slot + ".") }
            // A source retained for provenance has no staging socket. Socket-bound files are
            // verified as they stream into the multipart body, before its first network write.
            guard let socket = input.socket else {
                guard try await Task.detached(priority: .utility, operation: { try RunArtifacts.sha256(of: file) })
                    .value
                    == input.digest
                else { throw StudioError.message("Restore the original bytes for " + input.slot + ".") }
                continue
            }
            guard draft.value(socket) != nil else {
                throw StudioError.message("The submitted recipe has no input for \(input.slot).")
            }
            var name: String
            if ["adapter", "refpack"].contains(input.role) {
                guard let rental
                else { throw StudioError.message("This reference needs a managed H3 staging connection.") }
                if input.role == "adapter", input.checkpointVerified != true, let compute = rental.compute,
                   compute.combinedRenderPod != nil {
                    try await verifyCheckpoint(input, in: take.request, compute: compute)
                    take.inputs[index].checkpointVerified = true
                }
                name = try await rental.installTakeInput(input, file: file, takeID: take.id)
                name = try await bindStagedModel(
                    name, input: input, socket: socket, ltx: take.request.renderModel == .ltx25,
                    draft: &draft, adapters: &adapters
                )
            } else {
                if ["source", "placement", "dialogue"].contains(input.role) {
                    guard let rental else { throw StudioError.message("Stage this media on the approved render pod.") }
                    name = try await rental.installTakeInput(input, file: file, takeID: take.id)
                } else {
                    name = try await client.uploadInput(file, digest: input.digest)
                }
                draft.set(socket, .string(name))
            }
            take.inputs[index].stagedName = name
        }
        if !adapters.isEmpty {
            let address = CockpitLoRAValues.rows
            let pair = try CockpitLoRAValues.couple(
                at: address,
                value: .array(adapters),
                previous: draft.value(address)
            )
            for (socket, value) in pair {
                draft.set(socket, value)
            }
        }
        return try H3CockpitGraph.validatedRender(draft.nodes)
    }

    private func bindStagedModel(
        _ staged: String, input: TakeInput, socket: H3CockpitFieldAddress, ltx: Bool,
        draft: inout H3CockpitGraph.Draft, adapters: inout [JSONValue]
    ) async throws -> String {
        var name = staged
        if ltx, input.role == "adapter" {
            let inventory = try await client.installedChoices(classes: ["LoraLoaderModelOnly"])
            guard inventory.options["LoraLoaderModelOnly"]?["lora_name"]?.contains(name) == true else {
                throw StudioError.message("ComfyUI did not list the staged LTX-2.5 adapter.")
            }
            draft.set(socket, .string(name))
            return name
        }
        let inventory = try await client.installedChoices(classes: ["MMH3References"])
        if input.role == "adapter" {
            guard inventory.loras.contains(name)
            else { throw StudioError.message("H3 did not list the staged adapter.") }
            let strength = JSONValue.double(input.strength ?? 1)
            adapters.append(.object([
                "name": .string(name),
                "active": .bool(true),
                "strength": strength,
                "clipStrength": strength,
            ]))
        } else {
            let choices = inventory.options["MMH3References"]?[socket.input] ?? []
            let candidates = [
                input.role + ": " + name,
                input.role + ": " + (name as NSString).deletingPathExtension,
            ]
            guard let choice = candidates.first(where: choices.contains) else {
                throw StudioError
                    .message("The H3 references station did not recognize the staged \(input.role).")
            }
            name = choice
            draft.set(socket, .string(choice))
        }
        return name
    }

    private func verifyCheckpoint(_ input: TakeInput, in request: TakeRequest, compute: ComputeService) async throws {
        // Older receipts kept just the local digest. Compare the original run inventory before staging.
        guard let route = request.routes.first(where: { $0.slug == input.slot && $0.method == .adapter }),
              let run = route.runID, let path = route.checkpoint, let agent = compute.gpu.agent,
              try await agent.runFiles(runID: run).contains(where: {
                  $0.path == path && $0.sha256.lowercased() == input.digest
              }) else { throw StudioError.message("Retrieve the verified checkpoint for " + input.slot + ".") }
    }
}

extension TakeRequest {
    func draft(forGPU gpuID: String?) throws -> H3CockpitGraph.Draft {
        var draft = H3CockpitGraph.Draft(graph)
        let selector = H3CockpitFieldAddress(node: "50", input: "profile")
        guard let saved = draft.value(selector)?.stringValue, let gpuID else { return draft }
        guard let profile = CockpitPodInventory.profile(for: gpuID) else {
            throw StudioError.message("This render GPU has no verified H3 memory profile.")
        }
        if saved == profile { return draft }
        guard automaticVRAMProfile else {
            throw StudioError.message("The saved memory profile is " + saved + ". Choose " + profile + " for this GPU.")
        }
        try H3CockpitGraph.bundled().apply([selector: .string(profile)], to: &draft)
        return draft
    }
}

extension CockpitPodRental {
    /// Models and placement movies can exceed the Comfy and reverse proxy limits on a single multipart upload.
    func installTakeInput(_ input: TakeInput, file: URL, takeID: UUID) async throws -> String {
        let endpoint: URL
        let token: String
        let transport: any HTTPTransport
        let verify: () throws -> Void
        guard let lease = renderLease else {
            throw StudioError.message("Restore the approved render pod to stage its frozen inputs.")
        }
        if let compute, let saved = compute.combinedRenderPod, saved.pod.id == lease.id {
            let gpu = compute.gpu
            let revision = gpu.agentStartRevision
            guard let agentURL = gpu.agentURL, !gpu.agentToken.isEmpty else {
                throw StudioError.message("Restore the combined pod's agent connection.")
            }
            endpoint = agentURL
            token = gpu.agentToken
            transport = gpu.transport
            verify = {
                try gpu.requireCurrentAgentStart(revision)
                guard compute.combinedRenderPod?.pod.id == lease.id,
                      compute.jobs.permitsDispatch(lease.id, nil),
                      compute.jobs.records
                          .contains(where: { $0.id == takeID && $0.podID == lease.id && $0.state == .preparing }),
                      gpu.watchdogStatus?.runBudgetID == takeID.uuidString else { throw CancellationError() }
            }
        } else {
            let provider = try currentProvider()
            guard let receipt, receipt.account == SavedPod.fingerprint(provider.key), let policy = receipt.protection,
                  Self.validPodID(lease.id) else { throw StudioError.message("Restore the approved render pod.") }
            endpoint = RunPodProvider.proxyURL(podID: lease.id, port: CockpitPodProtection.jobControlPort)
            token = try policy.jobToken(accountKey: provider.key)
            transport = provider.transport
            // A health read that times out clears readyURL for a moment; a long upload through the proxy often
            // overlaps one. The lease is this pod, still running, still under the approved protection.
            verify = {
                guard !self.stopRequested, self.receipt?.protection == policy, self.receipt?.id == lease.id,
                      self.pod?.id == lease.id, self.pod?.isRunning == true else {
                    throw StudioError.message("The render lease changed while uploading the frozen input.")
                }
            }
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("take-input"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 600
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue(takeID.uuidString, forHTTPHeaderField: "X-Take-ID")
        request.setValue(input.role, forHTTPHeaderField: "X-Input-Role")
        request.setValue(file.pathExtension.lowercased(), forHTTPHeaderField: "X-Input-Format")
        request.setValue(input.digest, forHTTPHeaderField: "X-Input-Digest")
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        request.setValue(String(size), forHTTPHeaderField: "X-Input-Bytes")
        let wire: any HTTPTransport = if let session = transport as? URLSessionTransport {
            NoRedirectHTTPTransport(session: session.session, timeout: 600)
        } else { transport }
        return try await stageChunks(input, file: file, size: size, request: request, wire: wire, verify: verify)
    }

    private func stageChunks(
        _ input: TakeInput, file: URL, size: Int, request: URLRequest, wire: any HTTPTransport,
        verify: () throws -> Void
    ) async throws -> String {
        var request = request
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var offset = 0
        // A managed H3 rental boots the app's guard. Ask it to hash an existing scene
        // before repeating an upload when a fitting becomes a take on the same rental.
        var probe = input.role == "refpack" && compute?.combinedRenderPod == nil && lastGuardStatus?
            .acceptsRefPackProbe == true
        while offset < size {
            try Task.checkCancellation()
            let chunk: Data
            if probe {
                chunk = Data()
            } else if let data = try stream.read(upToCount: 4 * 1024 * 1024), !data.isEmpty {
                chunk = data
            } else {
                throw StudioError.message("Restore the complete frozen input before staging.")
            }
            try verify()
            request.setValue(String(offset), forHTTPHeaderField: "X-Input-Offset")
            request.httpBody = chunk
            let response = try await wire.send(request)
            try verify()
            offset += chunk.count
            guard response.status == 200, response.body.count <= 4096,
                  let reply = try JSONValue(parsing: response.body).objectValue,
                  let received = reply["received"]?.intValue,
                  received == offset || (probe && received == size) else {
                throw StudioError.message("The H3 guard could not stage the input. Review the render pod in Compute.")
            }
            probe = false
            if received == size, reply["digest"]?.stringValue == input.digest,
               let name = reply["name"]?.stringValue, !name.isEmpty { return name }
        }
        throw StudioError.message("The H3 guard did not verify the complete input digest.")
    }
}
