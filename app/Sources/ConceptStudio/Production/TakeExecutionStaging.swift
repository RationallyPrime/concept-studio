import ConceptCore
import Foundation

extension TakeRenderer {
    func stagedGraph(for take: inout TakeRecord, rental: CockpitPodRental?) async throws -> JSONObject {
        var draft = try take.request.draft(forGPU: rental?.receipt?.gpuID)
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
            if ["adapter", "refmod", "refpack"].contains(input.role) {
                guard let rental
                else { throw StudioError.message("This reference needs a managed H3 staging connection.") }
                name = try await rental.installTakeInput(input, file: file, takeID: take.id)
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
        let provider = try currentProvider()
        guard let receipt, receipt.account == SavedPod.fingerprint(provider.key), let policy = receipt.protection,
              let podID = receipt.id, Self.validPodID(podID), readyURL != nil else {
            throw StudioError.message("Restore the approved render pod to stage its frozen inputs.")
        }
        var request = URLRequest(url: RunPodProvider.proxyURL(podID: podID, port: CockpitPodProtection.jobControlPort)
            .appendingPathComponent("take-input"))
        request.httpMethod = "PUT"
        request.timeoutInterval = 600
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        try request.setValue("Bearer " + policy.jobToken(accountKey: provider.key), forHTTPHeaderField: "Authorization")
        request.setValue(takeID.uuidString, forHTTPHeaderField: "X-Take-ID")
        request.setValue(input.role, forHTTPHeaderField: "X-Input-Role")
        request.setValue(file.pathExtension.lowercased(), forHTTPHeaderField: "X-Input-Format")
        request.setValue(input.digest, forHTTPHeaderField: "X-Input-Digest")
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        request.setValue(String(size), forHTTPHeaderField: "X-Input-Bytes")
        let transport: any HTTPTransport = if let wire = provider.transport as? URLSessionTransport {
            NoRedirectHTTPTransport(session: wire.session, timeout: 600)
        } else { provider.transport }
        let stream = try FileHandle(forReadingFrom: file)
        defer { try? stream.close() }
        var offset = 0
        while let chunk = try stream.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard readyURL != nil, !stopRequested, self.receipt?.protection == policy, self.receipt?.id == podID else {
                throw StudioError.message("The render lease changed while uploading the frozen input.")
            }
            request.setValue(String(offset), forHTTPHeaderField: "X-Input-Offset")
            request.httpBody = chunk
            let response = try await transport.send(request)
            offset += chunk.count
            guard response.status == 200, response.body.count <= 4096,
                  let reply = try JSONValue(parsing: response.body).objectValue,
                  reply["received"]?.intValue == offset else {
                throw StudioError.message("The H3 guard could not stage the input. Review the render pod in Compute.")
            }
            if offset == size, reply["digest"]?.stringValue == input.digest,
               let name = reply["name"]?.stringValue, !name.isEmpty { return name }
        }
        throw StudioError.message("The H3 guard did not verify the complete input digest.")
    }
}
