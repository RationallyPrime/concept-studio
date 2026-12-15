import ConceptCore
import Foundation

struct CockpitPodInventory {
    static let templateID = "9c1fsdxfq5"
    /// Populate only after the standalone `concept-studio-render` image is published by digest and its
    /// RunPod template passes a cold-boot LTX-only trace showing zero H3 downloads.
    static let acceptedLTXTemplateID: String? = nil
    static let minimumCUDA = "13.0"
    static let port = 8188
    static let compactGPU = "NVIDIA GeForce RTX 5090"

    static func templateID(for profile: CockpitRentalProfile, ltxTemplateID: String?) throws -> String {
        switch profile {
        case .h3Only, .h3AndLTX:
            return templateID
        case .ltxOnly:
            guard let id = ltxTemplateID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                throw StudioError.message(
                    "LTX-2.5-only managed rentals require an approved guarded concept-studio-render template on "
                        + "RunPod. The H3 Lab boot-v2 template cannot isolate LTX-2.5 without H3 downloads."
                )
            }
            return id
        }
    }

    static func isVettedRenderImage(_ image: String?) -> Bool {
        guard let image = image?.trimmingCharacters(in: .whitespacesAndNewlines), !image.isEmpty else { return false }
        let pattern = #"^ghcr\.io/rationallyprime/concept-studio-render:[^\s@]+@sha256:[0-9a-f]{64}$"#
        return image.range(of: pattern, options: .regularExpression) != nil
    }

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
        let image: String?

        init(
            name: String,
            ports: [String],
            disk: Int,
            mounts: Mounts?,
            entrypoint: [String]?,
            cmd: [String]?,
            env: [String: String]?,
            image: String? = nil
        ) {
            self.name = name
            self.ports = ports
            self.disk = disk
            self.mounts = mounts
            self.entrypoint = entrypoint
            self.cmd = cmd
            self.env = env
            self.image = image
        }

        var protectedBootCommand: String? {
            guard entrypoint == ["/bin/bash", "-lc"], let cmd, cmd.count == 1,
                  cmd[0].contains("RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh"),
                  env?["RUNPOD_API_KEY"] == nil,
                  (env?["H3_OUTPUT_VOLUME"] ?? "/outputs") == "/outputs" else { return nil }
            return cmd[0]
        }

        /// True only for a guarded standalone `concept-studio-render` template (never the private H3 `boot-v2.sh` kit).
        var isGuardedRenderTemplate: Bool {
            let commandText = ((entrypoint ?? []) + (cmd ?? [])).joined(separator: " ")
            guard !commandText.contains("h3-pod-kit"), !commandText.contains("boot-v2.sh"),
                  env?["RUNPOD_API_KEY"] == nil,
                  (env?["RENDER_OUTPUT_DIRECTORY"] ?? "/outputs/output") == "/outputs/output" else {
                return false
            }
            if entrypoint == ["/opt/render/start-render.sh"], cmd?.isEmpty != false {
                return true
            }
            return entrypoint?.isEmpty != false && cmd?.isEmpty != false
                && CockpitPodInventory.isVettedRenderImage(image)
        }
    }

    struct Mounts: Decodable {
        let persistent: PersistentDisk?
    }

    struct PersistentDisk: Decodable {
        let size: Int
        let path: String
    }

    let templateID: String
    let profile: CockpitRentalProfile
    let template: Template
    let offers: [GPUOffer]

    init(
        templateID: String = CockpitPodInventory.templateID,
        profile: CockpitRentalProfile = .h3Only,
        template: Template,
        offers: [GPUOffer]
    ) {
        self.templateID = templateID
        self.profile = profile
        self.template = template
        self.offers = offers
    }
}

struct CockpitPodRejection: LocalizedError {
    let status: Int
    var profile: CockpitRentalProfile = .h3Only

    var errorDescription: String? {
        switch status {
        case 401, 403: "RunPod could not accept your key. Check it in Settings."
        case 402: "RunPod reports insufficient account balance. Add funds in RunPod."
        case 404:
            if profile == .ltxOnly {
                "The LTX-2.5 render pod template is unavailable to this RunPod account. "
                    + "Check that the approved concept-studio-render template is published and accessible."
            } else {
                "The H3 Lab pod template is unavailable to this RunPod account. "
                    + "Pod rendering requires access to the H3 Lab boot kit; "
                    + "use Render on RunPod Serverless… on the shot page instead."
            }
        case 409, 429: "This GPU is no longer available. Refresh the GPU list."
        default:
            "RunPod declined the \(profile == .ltxOnly ? "LTX-2.5" : "H3") rental (HTTP \(status)). "
                + "Refresh the offers and try again."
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

    func cockpitInventory(
        for profile: CockpitRentalProfile = .h3Only,
        templateID: String = CockpitPodInventory.templateID
    ) async throws -> CockpitPodInventory {
        async let templateResult = response(
            "templates/\(templateID)",
            accepting: [403, 404]
        )
        async let secureOffers = catalog(.secure, count: 1, minCudaVersion: CockpitPodInventory.minimumCUDA)
        let templateResponse = try await templateResult
        if templateResponse.status == 404 {
            throw CockpitPodRejection(status: 404, profile: profile)
        }
        if templateResponse.status == 403 {
            // Confirm whether the RunPod key itself is rejected or only the private template is inaccessible.
            _ = try await secureOffers
            throw CockpitPodRejection(status: 404, profile: profile)
        }
        let template = try JSONDecoder().decode(CockpitPodInventory.Template.self, from: templateResponse.body)
        guard template.ports.contains("\(CockpitPodInventory.port)/http"),
              let storage = template.mounts?.persistent, storage.path == "/outputs", storage.size > 0 else {
            throw StudioError.message(
                "The \(profile.podTitle) template needs a ComfyUI HTTP port and persistent /outputs storage."
            )
        }
        if profile == .ltxOnly {
            guard template.isGuardedRenderTemplate else {
                throw StudioError.message(
                    "The LTX-2.5 render template cannot isolate LTX-2.5 with spending and idle protection."
                )
            }
        } else {
            guard template.protectedBootCommand != nil else {
                throw StudioError.message("The H3 Lab template cannot carry spending and idle protection.")
            }
        }
        let offers = try await secureOffers.filter { offer in
            CockpitPodInventory.profile(for: offer.gpuID) != nil && offer.dataCenters?.contains {
                GPUStock($0.availability) != .none
            } == true
        }.sorted { ($0.price, $0.name) < ($1.price, $1.name) }
        return CockpitPodInventory(templateID: templateID, profile: profile, template: template, offers: offers)
    }

    func createCockpitPod(
        name: String,
        gpuID: String,
        protection: CockpitPodProtection,
        template: CockpitPodInventory.Template,
        templateID: String = CockpitPodInventory.templateID
    ) async throws -> RentedPod {
        let profile = protection.resolvedProfile
        guard CockpitPodInventory.profile(for: gpuID) != nil else {
            throw CockpitPodRejection(status: 422, profile: profile)
        }
        var payload: JSONObject = [
            "name": .string(name), "templateId": .string(templateID),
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
        if rejected.contains(result.status) { throw CockpitPodRejection(status: result.status, profile: profile) }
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
