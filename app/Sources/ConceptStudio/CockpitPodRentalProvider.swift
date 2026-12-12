import ConceptCore
import Foundation

struct CockpitPodInventory {
    static let templateID = "9c1fsdxfq5"
    static let minimumCUDA = "13.0"
    static let port = 8188
    static let compactGPU = "NVIDIA GeForce RTX 5090"

    static func profile(for gpuID: String) -> String? {
        switch gpuID {
        case compactGPU: "32 GB · RTX 5090"
        case "NVIDIA RTX PRO 6000 Blackwell Server Edition", "NVIDIA RTX PRO 6000 Blackwell Workstation Edition":
            "96 GB · RTX PRO 6000"
        default: nil
        }
    }

    struct Template: Decodable {
        let name: String
        let ports: [String]
        let disk: Int
        let mounts: Mounts?
        let entrypoint: [String]?
        let cmd: [String]?
        let env: [String: String]?

        var protectedBootCommand: String? {
            guard entrypoint == ["/bin/bash", "-lc"], let cmd, cmd.count == 1,
                  cmd[0].contains("RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh"),
                  env?["RUNPOD_API_KEY"] == nil,
                  (env?["H3_OUTPUT_VOLUME"] ?? "/outputs") == "/outputs" else { return nil }
            return cmd[0]
        }
    }

    struct Mounts: Decodable {
        let persistent: PersistentDisk?
    }

    struct PersistentDisk: Decodable {
        let size: Int
        let path: String
    }

    let template: Template
    let offers: [GPUOffer]
}

struct CockpitPodRejection: LocalizedError {
    let status: Int

    var errorDescription: String? {
        switch status {
        case 401, 403: "RunPod could not accept your key. Check it in Settings."
        case 402: "RunPod reports insufficient account balance. Add funds in RunPod."
        case 404:
            "The H3 Lab pod template is unavailable to this RunPod account. "
                + "Pod rendering requires access to the H3 Lab boot kit; "
                + "use Render on RunPod Serverless… on the shot page instead."
        case 409, 429: "This GPU is no longer available. Refresh the GPU list."
        default: "RunPod declined the H3 rental (HTTP \(status)). Refresh the offers and try again."
        }
    }
}

/// One element of `GET /v2/pods`. Other pods on the account need not match `RentedPod` (a CPU pod
/// has no `gpu`), so the name is read first and only this app's pods are decoded in full.
struct PodListEntry: Decodable {
    private struct Named: Decodable {
        let id: String?
        let name: String?
    }

    let id: String?
    let name: String?
    let pod: Result<RentedPod, any Error>

    init(from decoder: any Decoder) throws {
        let header = try? Named(from: decoder)
        id = header?.id
        name = header?.name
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
        async let templateResult = response(
            "templates/\(CockpitPodInventory.templateID)",
            accepting: [403, 404]
        )
        async let secureOffers = catalog(.secure, count: 1, minCudaVersion: CockpitPodInventory.minimumCUDA)
        let templateResponse = try await templateResult
        if templateResponse.status == 404 {
            throw CockpitPodRejection(status: 404)
        }
        if templateResponse.status == 403 {
            // Confirm whether the RunPod key itself is rejected or only the private template is inaccessible.
            _ = try await secureOffers
            throw CockpitPodRejection(status: 404)
        }
        let template = try JSONDecoder().decode(CockpitPodInventory.Template.self, from: templateResponse.body)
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
        for (key, value) in try protection.bootArguments(for: template, accountKey: key).pairs {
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
        let boot = try protection.bootArguments(for: template, accountKey: key)
        let result = try await response("pods/\(id)", method: "PATCH", body: boot)
        let updated = try JSONValue(parsing: result.body).objectValue
        let stopped = ["EXITED", "ERROR"]
        guard updated?["id"]?.stringValue == id,
              let status = updated?["status"]?.stringValue, stopped.contains(status),
              updated?["entrypoint"] == boot["entrypoint"], updated?["cmd"] == boot["cmd"],
              updated?["ports"] == boot["ports"] else {
            throw StudioError.message("RunPod did not confirm the new H3 Lab guard before resuming.")
        }
    }

    func cockpitPod(id: String) async throws -> RentedPod? {
        let result = try await response("pods/\(id)", accepting: [404])
        return result.status == 404 ? nil : try JSONDecoder().decode(RentedPod.self, from: result.body)
    }
}
