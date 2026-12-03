import ConceptCore
import Foundation

extension RunPodProvider {
    func cockpitInventory() async throws -> CockpitPodInventory {
        async let templateData = response("templates/\(CockpitPodInventory.templateID)").body
        async let secureOffers = catalog(.secure, count: 1, minCudaVersion: CockpitPodInventory.minimumCUDA)
        let template = try await JSONDecoder().decode(CockpitPodInventory.Template.self, from: templateData)
        guard template.ports.contains("\(CockpitPodInventory.port)/http"),
              let storage = template.mounts?.persistent, storage.path == "/outputs", storage.size > 0 else {
            throw StudioError.message("The H3 Lab template needs a ComfyUI HTTP port and persistent /outputs storage.")
        }
        let offers = try await secureOffers.filter { offer in
            CockpitPodInventory.profile(for: offer.gpuID) != nil && offer.dataCenters?.contains {
                GPUStock($0.availability) != .none
            } == true
        }.sorted { ($0.price, $0.name) < ($1.price, $1.name) }
        return CockpitPodInventory(template: template, offers: offers)
    }

    func createCockpitPod(name: String, gpuID: String) async throws -> RentedPod {
        guard CockpitPodInventory.profile(for: gpuID) != nil else { throw CockpitPodRejection(status: 422) }
        let payload: JSONObject = [
            "name": .string(name), "templateId": .string(CockpitPodInventory.templateID),
            "cloud": .string(GPUCloud.secure.rawValue),
            "gpu": .object([
                "id": .string(gpuID), "count": .int(1),
                "minCudaVersion": .string(CockpitPodInventory.minimumCUDA),
            ]),
        ]
        let rejected: Set = [400, 401, 402, 403, 404, 409, 422, 429]
        let result = try await response("pods", method: "POST", body: payload, accepting: rejected)
        if rejected.contains(result.status) { throw CockpitPodRejection(status: result.status) }
        return try JSONDecoder().decode(RentedPod.self, from: result.body)
    }

    func cockpitPod(id: String) async throws -> RentedPod? {
        let result = try await response("pods/\(id)", accepting: [404])
        return result.status == 404 ? nil : try JSONDecoder().decode(RentedPod.self, from: result.body)
    }
}
