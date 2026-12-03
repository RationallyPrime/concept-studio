import ConceptCore
import Foundation

/// One element of `GET /v2/pods`. Other pods on the account need not match `RentedPod` (a CPU pod
/// has no `gpu`), so the name is read first and only this app's pods are decoded in full.
struct PodListEntry: Decodable {
    private struct Named: Decodable { let name: String? }

    let name: String?
    let pod: Result<RentedPod, any Error>

    init(from decoder: any Decoder) throws {
        name = try? Named(from: decoder).name
        pod = Result(catching: { try RentedPod(from: decoder) })
    }
}

extension RunPodProvider {
    func cockpitPod(named name: String) async throws -> RentedPod? {
        let entries = try await podPages(PodListEntry.self, requireComplete: true)
        guard entries.allSatisfy({ $0.name != nil }) else {
            throw StudioError.message("RunPod returned a pod without a name. The rental could not be verified.")
        }
        let matches = entries.filter { $0.name == name }
        guard matches.count <= 1 else {
            throw StudioError
                .message("RunPod returned multiple matches for this rental. Check RunPod before renting again.")
        }
        return try matches.first?.pod.get()
    }

    func cockpitInventory() async throws -> CockpitPodInventory {
        async let templateData = response("templates/\(CockpitPodInventory.templateID)").body
        async let secureOffers = catalog(.secure, count: 1, minCudaVersion: CockpitPodInventory.minimumCUDA)
        let template = try await JSONDecoder().decode(CockpitPodInventory.Template.self, from: templateData)
        guard template.ports.contains("\(CockpitPodInventory.port)/http"),
              let storage = template.mounts?.persistent, storage.path == "/outputs", storage.size > 0 else {
            throw StudioError.message("The H3 Lab template needs a ComfyUI HTTP port and persistent /outputs storage.")
        }
        guard template.protectedBootCommand != nil else {
            throw StudioError.message("The H3 Lab template cannot carry spending and idle protection.")
        }
        let offers = try await secureOffers.filter { offer in
            CockpitPodInventory.profile(for: offer.gpuID) != nil && offer.dataCenters?.contains {
                GPUStock($0.availability) != .none
            } == true
        }.sorted { ($0.price, $0.name) < ($1.price, $1.name) }
        return CockpitPodInventory(template: template, offers: offers)
    }

    func createCockpitPod(
        name: String, gpuID: String, protection: CockpitPodProtection, template: CockpitPodInventory.Template
    ) async throws -> RentedPod {
        guard CockpitPodInventory.profile(for: gpuID) != nil else { throw CockpitPodRejection(status: 422) }
        var payload: JSONObject = [
            "name": .string(name), "templateId": .string(CockpitPodInventory.templateID),
            "cloud": .string(GPUCloud.secure.rawValue),
            "gpu": .object([
                "id": .string(gpuID), "count": .int(1),
                "minCudaVersion": .string(CockpitPodInventory.minimumCUDA),
            ]),
        ]
        for (key, value) in try protection.bootArguments(for: template).pairs {
            payload[key] = value
        }
        let rejected: Set = [400, 401, 402, 403, 404, 409, 422, 429]
        let result = try await response("pods", method: "POST", body: payload, accepting: rejected)
        if rejected.contains(result.status) { throw CockpitPodRejection(status: result.status) }
        return try JSONDecoder().decode(RentedPod.self, from: result.body)
    }

    func prepareCockpitPodResume(
        id: String, protection: CockpitPodProtection, template: CockpitPodInventory.Template
    ) async throws {
        guard id.range(of: #"^[a-zA-Z0-9]+$"#, options: .regularExpression) != nil else {
            throw StudioError.message("Check the H3 Lab pod ID before resuming.")
        }
        let boot = try protection.bootArguments(for: template)
        let result = try await response("pods/\(id)", method: "PATCH", body: boot)
        let updated = try JSONValue(parsing: result.body).objectValue
        let stopped = ["EXITED", "ERROR"]
        guard updated?["id"]?.stringValue == id,
              let status = updated?["status"]?.stringValue, stopped.contains(status),
              updated?["entrypoint"] == boot["entrypoint"], updated?["cmd"] == boot["cmd"] else {
            throw StudioError.message("RunPod did not confirm the new H3 Lab guard before resuming.")
        }
    }

    func cockpitPod(id: String) async throws -> RentedPod? {
        let result = try await response("pods/\(id)", accepting: [404])
        return result.status == 404 ? nil : try JSONDecoder().decode(RentedPod.self, from: result.body)
    }
}
