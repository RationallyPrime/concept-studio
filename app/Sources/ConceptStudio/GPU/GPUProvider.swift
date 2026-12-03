import ConceptCore
import Foundation
import Security

enum GPUCloud: String, Codable, Sendable {
    case secure = "SECURE"
    case community = "COMMUNITY"

    var receivesHubToken: Bool {
        self == .secure
    }

    var trustsAccountCredentials: Bool {
        self == .secure
    }
}

enum GPUStock: Int, Comparable, Sendable {
    case high, medium, low, none

    init(_ level: String?) {
        self = switch level {
        case "HIGH": .high
        case "MEDIUM": .medium
        case "LOW": .low
        default: .none
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct GPUOffer: Identifiable {
    struct Location: Decodable {
        let id: String
        let availability: String
    }

    let gpuID: String
    let cloud: GPUCloud
    let name: String
    let memory: Int
    let price: Double
    let maxCount: Int
    var dataCenters: [Location]?

    init(
        gpuID: String, cloud: GPUCloud = .secure, name: String, memory: Int, price: Double, maxCount: Int,
        dataCenters: [Location]? = nil
    ) {
        self.gpuID = gpuID
        self.cloud = cloud
        self.name = name
        self.memory = memory
        self.price = price
        self.maxCount = maxCount
        self.dataCenters = dataCenters
    }

    var id: String {
        "\(cloud.rawValue)/\(gpuID)"
    }

    func stock(in dataCenter: String? = nil) -> GPUStock {
        (dataCenters ?? []).filter { dataCenter == nil || $0.id == dataCenter }
            .map { GPUStock($0.availability) }.min() ?? .none
    }
}

private struct CatalogGPU: Decodable {
    struct PerCloud<Value: Decodable>: Decodable {
        let secure: Value?
        let community: Value?

        subscript(cloud: GPUCloud) -> Value? {
            cloud == .secure ? secure : community
        }
    }

    let id: String
    let name: String
    let memory: Int
    let secure: Bool?
    let community: Bool?
    let price: PerCloud<Double>?
    let maxCount: PerCloud<Int>?
    let dataCenters: [GPUOffer.Location]?

    func offer(in cloud: GPUCloud) -> GPUOffer? {
        guard (cloud == .secure ? secure : community) == true, let price = price?[cloud], price > 0,
              let maxCount = maxCount?[cloud], maxCount > 0 else { return nil }
        return GPUOffer(
            gpuID: id, cloud: cloud, name: name, memory: memory, price: price, maxCount: maxCount,
            dataCenters: dataCenters
        )
    }
}

struct GPUVolume: Identifiable, Codable {
    let id: String
    let name: String
    let size: Int
    let dataCenter: String
    var type: String?
}

struct RentedPod: Identifiable, Codable {
    struct GPUs: Codable {
        let count: Int
        /// RunPod's GPU type id, such as "NVIDIA RTX PRO 6000 Blackwell Server Edition".
        var id: String?
    }

    struct Mounts: Codable { let network: [PodNetworkMount]? }

    let id: String
    let status: String
    let cost: Double
    let gpu: GPUs
    var name: String?
    var mounts: Mounts?
    var cloud: String?
    var image: String?

    init(
        id: String, status: String, cost: Double, gpu: GPUs,
        name: String? = nil, mounts: Mounts? = nil, cloud: String? = nil,
        image: String? = nil
    ) {
        self.id = id
        self.status = status
        self.cost = cost
        self.gpu = gpu
        self.name = name
        self.mounts = mounts
        self.cloud = cloud
        self.image = image
    }

    var resolvedCloud: GPUCloud? {
        cloud.flatMap { GPUCloud(rawValue: $0.uppercased()) }
    }

    var volumeID: String? {
        mounts?.network?.first?.volumeId
    }

    var isRunning: Bool {
        !["EXITED", "ERROR", "TERMINATED"].contains(status)
    }

    var isFromThisApp: Bool {
        name.map(PodNaming.isFromThisApp) ?? false
    }
}

/// One element of `GET /v2/pods`. Other pods on the account need not match `RentedPod` (a CPU pod
/// has no `gpu`), so the name is read first and only this app's pods are decoded in full.
private struct PodListEntry: Decodable {
    private struct Named: Decodable { let name: String? }

    let name: String?
    let pod: Result<RentedPod, any Error>

    init(from decoder: any Decoder) throws {
        name = try? Named(from: decoder).name
        pod = Result(catching: { try RentedPod(from: decoder) })
    }
}

struct PodNetworkMount: Codable {
    let volumeId: String
}

enum PodPort {
    static let agent = 8800
    static let inference = 8000
}

enum PodNaming {
    static let prefix = "ConceptStudio"

    static func isFromThisApp(_ name: String) -> Bool {
        name == prefix || name.hasPrefix(prefix + "-")
    }

    static func name(project: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(project.map { allowed.contains($0) ? $0 : "-" }.prefix(48))
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? prefix : "\(prefix)-\(cleaned)"
    }
}

struct PodCreation {
    let name: String
    let offer: GPUOffer
    let count: Int
    let templateID: String
    let minCudaVersion: String
    let volume: GPUVolume?
    let env: [String: String]
}

enum PodSecrets {
    static let hubTokenName = "conceptstudio_hf_token"
    static let diagnosticsTokenName = "conceptstudio_logfire_token"
    static let agentPrefix = "conceptstudio_agent_"
    private static let marker = "RUNPOD_SECRET_"

    static func reference(_ name: String) -> String {
        "{{ \(marker)\(name) }}"
    }

    static func referencedName(in value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{{"), trimmed.hasSuffix("}}") else { return nil }
        let inner = trimmed.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
        guard inner.hasPrefix(marker), inner.count > marker.count else { return nil }
        return String(inner.dropFirst(marker.count))
    }

    static func newAgentSecretName() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw StudioError.message("Your Mac could not generate a key for the cloud GPU. Try again.")
        }
        return agentPrefix + bytes.map { String(format: "%02x", $0) }.joined()
    }
}

protocol GPUProvider: Sendable {
    func offers(count: Int, minCudaVersion: String) async throws -> [GPUOffer]
    func volumes() async throws -> [GPUVolume]
    func create(_ request: PodCreation) async throws -> RentedPod
    func status(id: String) async throws -> RentedPod
    func exists(id: String) async throws -> Bool
    func list() async throws -> [RentedPod]
    func start(id: String) async throws -> RentedPod?
    func stop(id: String) async throws
    func terminate(id: String) async throws
    func url(for pod: RentedPod, port: Int) -> URL
    func storeSecret(name: String, value: String) async throws
    func deleteSecret(name: String) async throws
    func orphanedSecrets(prefix: String) async throws -> [String]
}

private struct PodPage<Entry: Decodable>: Decodable {
    struct Pagination: Decodable {
        let nextCursor: String?
        let hasNextPage: Bool
    }

    let pods: [Entry]
    let pagination: Pagination?
}

struct RunPodProvider: GPUProvider {
    static let podDiskGB = 300

    let key: String
    let transport: any HTTPTransport
    private let origin = URL(string: "https://api.runpod.io/v2")!

    func offers(count: Int, minCudaVersion: String) async throws -> [GPUOffer] {
        async let secure = catalog(.secure, count: count, minCudaVersion: minCudaVersion)
        async let community = catalog(.community, count: count, minCudaVersion: minCudaVersion)
        let optional = await (try? community) ?? []
        return try await (secure + optional).sorted {
            ($0.price, $0.cloud == .secure ? 0 : 1) < ($1.price, $1.cloud == .secure ? 0 : 1)
        }
    }

    private func catalog(_ cloud: GPUCloud, count: Int, minCudaVersion: String) async throws -> [GPUOffer] {
        struct Result: Decodable { let gpus: [CatalogGPU] }
        let data = try await call("catalog/gpus", query: [
            URLQueryItem(name: "include", value: "AVAILABILITY"), URLQueryItem(name: "product", value: "POD"),
            URLQueryItem(name: "cloud", value: cloud.rawValue), URLQueryItem(name: "count", value: String(count)),
            URLQueryItem(name: "minCudaVersion", value: minCudaVersion),
        ])
        return try JSONDecoder().decode(Result.self, from: data).gpus.compactMap { $0.offer(in: cloud) }
    }

    func volumes() async throws -> [GPUVolume] {
        struct Result: Decodable { let networkVolumes: [GPUVolume] }
        return try await JSONDecoder().decode(Result.self, from: call("network-volumes")).networkVolumes
    }

    func create(_ request: PodCreation) async throws -> RentedPod {
        guard [1, 2, 4].contains(request.count), request.count <= request.offer.maxCount else {
            throw StudioError.message("Choose 1, 2 or 4 GPUs available for this GPU type.")
        }
        guard request.volume == nil || request.offer.cloud == .secure else {
            throw StudioError.message("Saved storage works only with Secure Cloud GPUs. Choose a Secure Cloud GPU.")
        }
        var payload: JSONObject = [
            "name": .string(request.name), "templateId": .string(request.templateID),
            "cloud": .string(request.offer.cloud.rawValue),
            "gpu": .object([
                "id": .string(request.offer.gpuID),
                "count": .int(request.count),
                "minCudaVersion": .string(request.minCudaVersion),
                "minRamPerGpu": .int(60),
            ]),
            "disk": .int(50),
            "ports": .array(["\(PodPort.agent)/http", "\(PodPort.inference)/http", PodSSH.port].map(JSONValue.string)),
            "env": .object(JSONObject(
                request.env.sorted { $0.key < $1.key }.map { ($0.key, JSONValue.string($0.value)) }
            )),
        ]
        if let volume = request.volume {
            payload["dataCenterIds"] = .array([.string(volume.dataCenter)])
            payload["mounts"] = .object(["network": .array([.object([
                "volumeId": .string(volume.id), "path": .string("/workspace"),
            ])])])
        } else {
            // A pod volume survives stop/restart; a container disk does not. It cannot
            // follow a replacement pod, and is deleted only when this pod is removed.
            payload["mounts"] = .object(["persistent": .object([
                "size": .int(Self.podDiskGB), "path": .string("/workspace"),
            ])])
        }
        return try await JSONDecoder().decode(RentedPod.self, from: call("pods", method: "POST", body: payload))
    }

    func status(id: String) async throws -> RentedPod {
        try await JSONDecoder().decode(RentedPod.self, from: call("pods/\(id)"))
    }

    func reportedOfflineGPUCharges(
        podID: String, interval: SavedPod.OfflineGPUCharges
    ) async throws -> (total: Double, highestHourlyCharge: Double) {
        struct Record: Decodable {
            let podId: String
            let startTime: Date
            let endTime: Date
            let gpuAmount: Double
        }
        struct Response: Decodable { let records: [Record] }
        let first = Date(timeIntervalSince1970: ceil(interval.lastRunningAt.timeIntervalSince1970 / 3600) * 3600)
        let last = Date(timeIntervalSince1970: floor(interval.firstStoppedAt.timeIntervalSince1970 / 3600) * 3600)
        guard first < last else { return (0, 0) }
        let data = try await call("billing/pods", query: [
            URLQueryItem(name: "podId", value: podID),
            URLQueryItem(name: "bucketSize", value: "hour"),
            URLQueryItem(name: "startTime", value: first.formatted(.iso8601)),
            URLQueryItem(name: "endTime", value: last.formatted(.iso8601)),
        ])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: .iso8601) { return date }
            return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        let records = try decoder.decode(Response.self, from: data).records
        var seen = Set<Date>()
        var charged = 0.0
        var highestHourlyCharge = 0.0
        for record in records {
            guard record.podId == podID, record.startTime >= first, record.endTime <= last,
                  record.startTime.timeIntervalSince(first).truncatingRemainder(dividingBy: 3600) == 0,
                  record.endTime.timeIntervalSince(record.startTime) == 3600,
                  record.gpuAmount.isFinite, record.gpuAmount >= 0, seen.insert(record.startTime).inserted
            else { throw StudioError.message("RunPod returned inconsistent hourly GPU billing records.") }
            charged += record.gpuAmount
            highestHourlyCharge = max(highestHourlyCharge, record.gpuAmount)
        }
        return (charged, highestHourlyCharge)
    }

    func exists(id: String) async throws -> Bool {
        try await response("pods/\(id)", accepting: [404]).status != 404
    }

    func list() async throws -> [RentedPod] {
        var pods: [RentedPod] = []
        for entry in try await podPages(PodListEntry.self) where entry.name.map(PodNaming.isFromThisApp) == true {
            try pods.append(entry.pod.get())
        }
        return pods
    }

    func cockpitInventory() async throws -> CockpitPodInventory {
        async let templateData = call("templates/\(CockpitPodInventory.templateID)")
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

    func cockpitPod(named name: String) async throws -> RentedPod? {
        let matches = try await podPages(PodListEntry.self).filter { $0.name == name }
        guard matches.count <= 1 else {
            throw StudioError
                .message("RunPod returned multiple matches for this rental. Check RunPod before renting again.")
        }
        return try matches.first?.pod.get()
    }

    func cockpitPod(id: String) async throws -> RentedPod? {
        let result = try await response("pods/\(id)", accepting: [404])
        return result.status == 404 ? nil : try JSONDecoder().decode(RentedPod.self, from: result.body)
    }

    /// Every pod on the account, newest first, across the cursor-paginated pages.
    private func podPages<Entry: Decodable>(_: Entry.Type) async throws -> [Entry] {
        var entries: [Entry] = []
        var cursor: String?
        for _ in 0 ..< 20 {
            var query = [URLQueryItem(name: "limit", value: "200")]
            if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
            let page = try await JSONDecoder().decode(PodPage<Entry>.self, from: call("pods", query: query))
            entries.append(contentsOf: page.pods)
            guard page.pagination?.hasNextPage == true, let next = page.pagination?.nextCursor else { break }
            cursor = next
        }
        return entries
    }

    func start(id: String) async throws -> RentedPod? {
        let data = try await call("pods/\(id)/action", method: "POST", body: ["action": .string("start")])
        guard let updated = try? JSONDecoder().decode(RentedPod.self, from: data), updated.id == id else { return nil }
        return updated
    }

    func stop(id: String) async throws {
        _ = try await call("pods/\(id)/action", method: "POST", body: ["action": .string("stop")])
    }

    /// A pod that no longer exists (removed in RunPod's console or by another tool) counts as removed.
    func terminate(id: String) async throws {
        _ = try await call("pods/\(id)", method: "DELETE", accepting: [404])
    }

    private struct Secret: Decodable {
        let id: String
        let name: String
    }

    private struct SecretList: Decodable { let secrets: [Secret] }

    /// `GET account/secrets?name=` filters case-insensitively; the exact name is kept here.
    private func secrets(named name: String) async throws -> [Secret] {
        let listed = try await JSONDecoder().decode(
            SecretList.self, from: call("account/secrets", query: [URLQueryItem(name: "name", value: name)])
        )
        return listed.secrets.filter { $0.name == name }
    }

    func storeSecret(name: String, value: String) async throws {
        if let existing = try await secrets(named: name).first {
            _ = try await call("account/secrets/\(existing.id)", method: "PATCH", body: ["value": .string(value)])
        } else {
            _ = try await call("account/secrets", method: "POST", body: [
                "name": .string(name), "value": .string(value),
                "description": .string("Written by ConceptStudio and referenced from its pods' environment."),
            ])
        }
    }

    func deleteSecret(name: String) async throws {
        for secret in try await secrets(named: name) {
            _ = try await call("account/secrets/\(secret.id)", method: "DELETE")
        }
    }

    func orphanedSecrets(prefix: String) async throws -> [String] {
        struct Environment: Decodable { let env: [String: String]? }
        let names = try await JSONDecoder().decode(SecretList.self, from: call("account/secrets")).secrets
            .map(\.name).filter { $0.hasPrefix(prefix) }
        guard !names.isEmpty else { return [] }
        var referenced: Set<String> = []
        for pod in try await podPages(Environment.self) {
            for value in (pod.env ?? [:]).values {
                if let name = PodSecrets.referencedName(in: value) { referenced.insert(name) }
            }
        }
        return names.filter { !referenced.contains($0) }.sorted()
    }

    /// RunPod's HTTP proxy: `https://<pod-id>-<port>.proxy.runpod.net` (POD-SPEC §1).
    func url(for pod: RentedPod, port: Int) -> URL {
        Self.proxyURL(podID: pod.id, port: port)
    }

    static func proxyURL(podID: String, port: Int) -> URL {
        URL(string: "https://\(podID)-\(port).proxy.runpod.net")!
    }

    private func call(
        _ path: String, method: String = "GET", body: JSONObject? = nil, query: [URLQueryItem] = [],
        accepting accepted: Set<Int> = []
    ) async throws -> Data {
        try await response(path, method: method, body: body, query: query, accepting: accepted).body
    }

    private func response(
        _ path: String, method: String = "GET", body: JSONObject? = nil, query: [URLQueryItem] = [],
        accepting accepted: Set<Int> = []
    ) async throws -> (status: Int, body: Data) {
        var components = URLComponents(url: origin.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { components.queryItems = query }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = JSONValue.object(body).pythonDumpsData()
        }
        let response = try await transport.send(request)
        guard (200 ..< 300).contains(response.status) || accepted.contains(response.status) else {
            let problem = try? JSONValue(parsing: response.body).objectValue
            let detail = problem?["detail"]?.stringValue
                ?? problem?["message"]?.stringValue ?? problem?["error"]?.stringValue
            let violations = problem?["errors"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let explanation = ([detail].compactMap(\.self) + violations)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
            if !explanation.isEmpty {
                throw StudioError.message("RunPod (\(response.status)): " + explanation)
            }
            switch response.status {
            case 401, 403: throw StudioError.message("RunPod could not accept your key. Check it in Settings.")
            case 402: throw StudioError.message("RunPod reports insufficient account balance. Add funds in RunPod.")
            case 409, 429, 503:
                throw StudioError.message("This cloud GPU is not available now. Refresh the list or choose another.")
            default:
                throw StudioError.message("RunPod could not complete this action (\(response.status)). "
                    + "Check your account and try again.")
            }
        }
        return (response.status, response.body)
    }
}

actor DemoGPUProvider: GPUProvider {
    private var pods: [String: RentedPod] = [:]
    private var nextID = 0

    func offers(count: Int, minCudaVersion: String) -> [GPUOffer] {
        [
            GPUOffer(
                gpuID: "demo-80", name: "Demo GPU", memory: 80, price: 1.50, maxCount: 4,
                dataCenters: [.init(id: "demo", availability: "HIGH")]
            ),
            GPUOffer(
                gpuID: "demo-80", cloud: .community, name: "Demo GPU", memory: 80, price: 0.90,
                maxCount: 4, dataCenters: [.init(id: "demo-community", availability: "MEDIUM")]
            ),
        ]
    }

    func volumes() -> [GPUVolume] {
        [GPUVolume(id: "demo-volume", name: "Demo saved storage", size: 100, dataCenter: "demo")]
    }

    func create(_ request: PodCreation) -> RentedPod {
        nextID += 1
        let pod = RentedPod(
            id: "demo-\(nextID)", status: "RUNNING",
            cost: request.offer.price * Double(request.count), gpu: .init(count: request.count),
            name: request.name, cloud: request.offer.cloud.rawValue
        )
        pods[pod.id] = pod
        return pod
    }

    func status(id: String) throws -> RentedPod {
        guard let pod = pods[id] else { throw StudioError.message("Demo GPU no longer exists.") }
        return pod
    }

    func exists(id: String) -> Bool {
        pods[id] != nil
    }

    func list() -> [RentedPod] {
        Array(pods.values)
    }

    func start(id: String) throws -> RentedPod? {
        let pod = try status(id: id)
        let updated = RentedPod(id: id, status: "RUNNING", cost: 1.5, gpu: pod.gpu, name: pod.name)
        pods[id] = updated
        return updated
    }

    func stop(id: String) throws {
        let pod = try status(id: id)
        pods[id] = RentedPod(id: id, status: "EXITED", cost: 0, gpu: pod.gpu, name: pod.name)
    }

    func terminate(id: String) {
        pods.removeValue(forKey: id)
    }

    nonisolated func url(for pod: RentedPod, port: Int) -> URL {
        URL(string: "https://demo.invalid:\(port)")!
    }

    /// The demo has no account: secrets are accepted and forgotten.
    func storeSecret(name: String, value: String) {}

    func deleteSecret(name: String) {}

    func orphanedSecrets(prefix: String) -> [String] {
        []
    }
}
