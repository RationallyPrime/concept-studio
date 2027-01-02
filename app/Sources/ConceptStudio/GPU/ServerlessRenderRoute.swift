import ConceptCore
import Foundation
import PrevisCore

/// The two H3 queues keep their existing names, model pins and saved endpoint keys.
/// LTX uses a separate worker. Each queue pins its tested worker by digest.
enum ServerlessRenderRoute: Hashable, CaseIterable {
    case solar(SolarMode)
    case reframe, performance
    case h3(H3VideoVariant)
    case cockpit(H3VideoVariant)
    case nativeH3, h3Encoder, h3Renderer
    case h3Image
    case ltx25

    static let fl2va = Self.h3(.fl2va)
    static let ref2va = Self.h3(.ref2va)
    static let allCases = H3VideoVariant.allCases.map(Self.h3) + [
        .reframe, .performance,
        .nativeH3,
        .h3Encoder,
        .h3Renderer,
        .h3Image,
        .ltx25,
    ]
        + H3VideoVariant.allCases.map(Self.cockpit) + SolarMode.allCases.map(Self.solar)
    static let cockpitImage =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-cockpit-b860eae18604"
            + "@sha256:b860eae1860495d7cb0fc5e58c9aa9a416996e4aa569d7f62836d6e2fd5632bc"
    static let ltxImage: String? =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-ltx-8bdd1eb9c9e5"
            + "@sha256:8bdd1eb9c9e556fd523491e207ecc350e52a3b8c440c1cad8a2be94849e74cd1"
    /// The released still worker predates adapters and refuses their graph. Change this with its image below.
    /// `AdapterModel.limit` turns it into everything Studio says and offers about these adapters.
    static let stillWorkerLoadsAdapters = false
    static let unsupportedLTX = "Check the LTX recipe, references and adapter files. LTX cannot save a latent."
    static let unavailable = "This build has no verified LTX-2.5 worker."
    private static let ltx = ModelTable.shared.row(id: ShotRenderModel.ltx25.rawValue)

    var usesStudioLocations: Bool {
        isNative || solarMode != nil || self == .performance || self == .reframe
    }

    var isNative: Bool {
        previousNativeQueue != nil
    }

    /// Original queue IDs still identify submitted jobs. A new image gets
    /// a separate endpoint so clients on the preceding release keep working.
    var previousNativeQueue: String? {
        switch self {
        case .h3Encoder: "native-h3-encoder-4090-v2"
        case .h3Renderer: "native-h3-renderer-5090-v2"
        case .nativeH3: "native-h3-ref2va-v2-5090"
        case .h3, .cockpit, .h3Image, .ltx25, .solar, .reframe, .performance: nil
        }
    }

    var rawValue: String {
        if self == .performance { return "performance-v1" }
        if self == .reframe { return "reframe-v1" }
        if let solarMode { return "solar-" + solarMode.rawValue + "-v2" }
        if let previousNativeQueue { return previousNativeQueue + "-lean" }
        if case let .h3(variant) = self { return variant.rawValue }
        if case let .cockpit(variant) = self { return "cockpit-" + variant.rawValue }
        if self == .h3Image { return "h3-image" }
        return ShotRenderModel.ltx25.rawValue
    }

    var title: String {
        switch self {
        case .performance: "Perform recorded line · RTX 5090"
        case .reframe: "ReFrame · RTX PRO 6000"
        case let .solar(mode): mode.title
        case .h3Encoder: "Prepare Ref2VA · RTX 4090"
        case .h3Renderer: "Render Ref2VA · RTX 5090"
        case .nativeH3: "Native Ref2VA · RTX 5090"
        case .h3Image: "H3 Image"
        case let .h3(variant): variant.title
        case let .cockpit(variant): "Cockpit · " + variant.title
        case .ltx25: ShotRenderModel.ltx25.title
        }
    }

    var repo: String {
        switch self {
        case .performance: "TMElyralab/MuseTalk"
        case .reframe: "RationallyPrime/h3-reframe-int8"
        case .solar: "RationallyPrime/h3-solar-short-fused-int8"
        case .nativeH3: "RationallyPrime/h3-native-ref2va-v2-int8"
        case .h3Encoder, .h3Image: "RationallyPrime/h3-native-qwen-encoder-nvfp4"
        case .h3Renderer: "RationallyPrime/h3-native-ref2va-v2-renderer-int8"
        case .ltx25: Self.ltx?.modelRef ?? ""
        case .h3, .cockpit: H3VideoVariant.repo
        }
    }

    var modelPageURL: URL {
        URL(string: "https://huggingface.co/" + repo)!
    }

    var revision: String {
        switch self {
        case .performance: "b32b9e5e6dcb70f4c9206ca35d094a6e9eec5975"
        case .reframe: "02e3d2eb805e9e782c3ead3281f020974878a33d"
        case .solar: "c6ad4b0985e0ff6b24738ef57a5fa3c8c88846c7"
        case .nativeH3: "7d5c0838587ae55d44e61c91244103015f81550e"
        case .h3Encoder, .h3Image: "af6abeda1bd54b2711925ac7585406d89c3965f1"
        case .h3Renderer: "d877fbd39f3897c3f05aa0f573a7913358cc2ce6"
        case let .h3(variant), let .cockpit(variant): variant.revision
        case .ltx25: Self.ltx?.source.revision ?? ""
        }
    }

    var name: String {
        "concept-studio-" + rawValue
    }

    var reference: String {
        "https://huggingface.co/\(repo):\(revision)"
    }

    var pool: String {
        self == .h3Encoder ? "ADA_24" : (isNative || solarMode == .economy || self == .performance) ? "ADA_32_PRO" :
            H3VideoVariant.pool
    }

    /// When one job stops unless its own size needs longer (`ShotPlan.renderLimit`).
    var timeout: TimeInterval {
        if solarMode != nil { return 1080 }
        if self == .h3Image { return 600 }
        return self == .h3Encoder ? 330 : isNative ? 1800 : H3VideoVariant.timeout
    }

    /// The queue's own limit. Every job states a shorter one unless it is a very long shot.
    var queueTimeout: TimeInterval {
        switch self {
        case .h3, .cockpit: H3VideoVariant.longestRender
        default: timeout
        }
    }

    var maximumRate: Double {
        self == .h3Encoder ? 1.5 : (isNative || solarMode == .economy || self == .performance) ? 2 : H3VideoVariant
            .maximumRate
    }

    static let hubToken = JSONValue.string(PodSecrets.reference(H3VideoVariant.secret))

    /// The worker gets the token's reference only when the person has a token for it to read.
    func environment(readsHub: Bool) -> JSONObject {
        var values = environment
        if readsHub { values["HF_TOKEN"] = Self.hubToken }
        return values
    }

    /// The model whose licence covers what this worker makes. Hugging Face collects LTX-2.5's own acceptance
    /// before it gives access, and MuseTalk is not in the model table.
    var licensedModel: String? {
        switch self {
        case .ltx25, .performance: nil
        case .h3Image: "minimax-h3-image"
        case .solar, .reframe, .h3, .cockpit, .nativeH3, .h3Encoder, .h3Renderer: "minimax-h3"
        }
    }

    /// Every pinned model the job downloads, for the access check before anything is sent.
    var models: [Self] {
        self == .h3Renderer ? [self, .h3Encoder] : [self]
    }

    var environment: JSONObject {
        if solarMode != nil || self == .performance || self == .reframe {
            return [
                "RENDER_TIMEOUT_SECONDS": .string(String(Int(timeout) - 80)),
                "SOLAR_MODE": .string(self == .performance || self == .reframe ? "short" : "fused-int8"),
            ]
        }
        if case let .cockpit(variant) = self { return Self.h3(variant).environment }
        if isNative {
            var env: JSONObject = [
                "RENDER_TIMEOUT_SECONDS": .string(String(Int(timeout) - 70)),
            ]
            if self == .h3Encoder { env["H3_ROLE"] = .string("encoder") }
            if self == .h3Renderer { env["H3_ROLE"] = .string("renderer") }
            return env
        }
        if self == .h3Image {
            return [
                "STILL_MODEL_REPO": .string(repo),
                "RENDER_REVISION": .string(revision),
                "RENDER_INVENTORY_SHA256": .string("e34c04a4a6224695036488f0db3278f76ddc2d5b0537c39852803a9a5fd74f28"),
                "RENDER_TIMEOUT_SECONDS": .string(String(Int(timeout) - 80)),
            ]
        }
        var values: JSONObject = [
            "RENDER_REVISION": .string(revision),
            "RENDER_TIMEOUT_SECONDS": .string(String(Int(queueTimeout) - 80)),
        ]
        if case let .h3(variant) = self {
            values["RENDER_INVENTORY_SHA256"] = .string(variant == .fl2va
                ? "189b04087306fb098a6fcc6a4336ccea6c659f705f426a16fa7b2534c5202951"
                : "d856fa4ec17526c96b51cbddf656247388eff09011ecd836d3be374eeea6a042")
        }
        return values
    }

    func image(ltxImage: String? = Self.ltxImage) throws -> String {
        if self == .performance {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-speech-0483afd34330"
                + "@sha256:0483afd34330b7412b19cad485cf9fc2a9a508eb561ae828774697e60714b2f1"
        }
        if self == .reframe {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-reframe-f03dbeb6446e"
                + "@sha256:f03dbeb6446e12666321f3b90d7d33c26e5889c063c326af3ed9e6e6eee820ee"
        }
        if self == .h3Encoder {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-encoder-d4114b03a640"
                + "@sha256:d4114b03a6401b9ae1c3e3844ac0da289dd66b2d64b8f88716d39d72d3cb39d3"
        }
        if self == .h3Renderer {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-renderer-403a72b4dcce"
                + "@sha256:403a72b4dccef3e0c4450c42cb830a474520349526a46a224d16192953e5d165"
        }
        if self == .nativeH3 {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-combined-7678d90498d9"
                + "@sha256:7678d90498d96ded074d8194f30a41e87c16c38fb4ee908001e33cd2a39b6055"
        }
        if solarMode != nil {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-quant-85edeedbcd41"
                + "@sha256:85edeedbcd41156cb76d6a1bb2dfee278043579d4116cf05c24992c34a297dac"
        }
        if case .cockpit = self { return Self.cockpitImage }
        if self == .h3Image {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-still-40b8a3b7348a"
                + "@sha256:40b8a3b7348a92f27a979be7ca7850ad514d6fa8c7467cedde560635242546a9"
        }
        guard self == .ltx25 else { return H3VideoVariant.renderImage }
        guard let ltxImage, ltxImage.wholeMatch(of: /[^@]+@sha256:[a-f0-9]{64}/) != nil,
              !repo.isEmpty, revision.wholeMatch(of: /[a-f0-9]{40}/) != nil else {
            throw StudioError.message(Self.unavailable)
        }
        return ltxImage
    }
}

extension H3VideoVariant {
    static let renderImage =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:studio-h3-2323a0be27d8"
            + "@sha256:2323a0be27d8c96218a644c271d70c1cdf07054926c3d6276d5012782fec3261"
    static let repo = "RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned"
    static let modelPageURL = URL(string: "https://huggingface.co/" + repo)!
    static let tokenSettingsURL = URL(string: "https://huggingface.co/settings/tokens")!
    static let pool = "BLACKWELL_96"
    static let timeout: TimeInterval = 900
    static let longestRender: TimeInterval = 3 * 3600
    static let secret = "conceptstudio_render_read"
    static let maximumRate = 4.0

    var revision: String {
        switch self {
        case .fl2va: "41cacf3a1e5d340a1d5a5667f1e5e72c1fbff0b9"
        case .ref2va: "3c8cbd87412df3c81a6b46fd942b52e6279395d9"
        }
    }

    init(graph: JSONObject) throws {
        let field = H3CockpitFieldAddress(node: "41", input: "unet_name")
        guard let checkpoint = H3CockpitGraph.value(at: field, in: graph)?.stringValue else {
            throw StudioError.message("The frozen take has no checkpoint.")
        }
        try self.init(checkpoint: checkpoint)
    }

    init(checkpoint: String) throws {
        let field = H3CockpitFieldAddress(node: "41", input: "unet_name")
        if checkpoint == ShotPlan.referenceCheckpoint {
            self = .ref2va
        } else if try checkpoint == (H3CockpitGraph.bundled()).value(at: field)?.stringValue {
            self = .fl2va
        } else {
            throw StudioError.message("The serverless renderer has no cache for \(checkpoint).")
        }
    }
}

/// A pinned repo the worker's read token cannot open. Direct `resolve` callers surface its
/// granular HTTP error; `pin` catches it to state whether any RefPack had already been uploaded.
struct RenderHubUnreadable: LocalizedError, Equatable {
    let repo: String
    let dataset: Bool
    let status: Int

    var repoLabel: String {
        dataset ? "datasets/\(repo)" : repo
    }

    var errorDescription: String? {
        if status == 401 || status == 403 {
            return "This read token does not have read permission for \(repoLabel) (HTTP \(status)). "
                + "Grant read access to that repo on Hugging Face, or use a read token from an account "
                + "that can read it."
        }
        if status == 404 {
            return "Could not find \(repoLabel) on Hugging Face (HTTP 404). "
                + "Check the repository name or grant this read token read access if it is private."
        }
        return "Could not read \(repoLabel) from Hugging Face (HTTP \(status)). Try again."
    }
}

/// Hugging Face refused the model to a worker without an account. The take can still render with a token.
struct RenderModelGated: LocalizedError, Equatable {
    let repo: String

    var errorDescription: String? {
        "The model for this take is not open to everyone on Hugging Face yet. Nothing was sent. "
            + "Request access at huggingface.co/\(repo), then add your Hugging Face read token in "
            + "Set up filmmaking."
    }
}

/// A resolved file is recorded on the take. Never follow a moving Hub branch during rendering.
struct RenderHubFile: Codable, Equatable, Sendable {
    let url: String
    let sha256: String
    let bytes: Int

    var value: JSONValue {
        .object(["url": .string(url), "sha256": .string(sha256), "bytes": .int(bytes)])
    }
}

/// An empty token reads public files without an account.
struct RenderHub {
    let token: String
    let transport: any HTTPTransport

    private enum AccessTarget {
        case tokenCheck
        case renderModel(String, anonymous: Bool)
        case repository(id: String, dataset: Bool)

        func failure(status: Int) -> any Error {
            switch self {
            case .tokenCheck:
                if status == 401 || status == 403 {
                    return StudioError.message(
                        "Hugging Face rejected this read token (HTTP \(status)). "
                            + "Paste a valid read token from Hugging Face Token Settings."
                    )
                }
                return StudioError.message("Could not verify the Hugging Face read token (HTTP \(status)). Try again.")
            case let .renderModel(repo, anonymous):
                if anonymous, [401, 403, 404].contains(status) { return RenderModelGated(repo: repo) }
                if [401, 403, 404].contains(status) {
                    return StudioError.message(
                        "This read token cannot access the gated render model \(repo) "
                            + "(HTTP \(status)). Request access on its Hugging Face page with the token’s account, "
                            + "and grant read permission to that repo if you use a fine-grained token."
                    )
                }
                return StudioError.message(
                    "Could not check access to the render model \(repo) (HTTP \(status)). Try again."
                )
            case let .repository(id, dataset):
                return RenderHubUnreadable(repo: id, dataset: dataset, status: status)
            }
        }
    }

    private func request(_ url: URL, method: String = "GET", target: AccessTarget) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        // Hub file HEADs redirect to signed storage. Credential-bearing API requests stay on the API host.
        let client = method == "HEAD" ? transport : transport.refusingRedirects()
        let response = try await client.send(request)
        guard (200 ..< 300).contains(response.status) else {
            throw target.failure(status: response.status)
        }
        return response.body
    }

    /// The connection this job may use. A take that reads only open files needs no token, so a missing or
    /// expired one never stops it. Everything else keeps the read-only check.
    func access(to route: ServerlessRenderRoute, privateInputs: Bool) async throws -> RenderHub {
        guard !token.isEmpty else {
            guard !privateInputs else { throw StudioError.message(Self.needsToken) }
            try await checkModels(route)
            return self
        }
        do {
            try await checkReadToken()
            try await checkModels(route)
            return self
        } catch {
            try Task.checkCancellation()
            let open = RenderHub(token: "", transport: transport)
            guard !privateInputs, await (try? open.checkModels(route)) != nil else { throw error }
            return open
        }
    }

    static let needsToken = "This render uses files the worker reads from Hugging Face. "
        + "Add your read token in Set up filmmaking first."

    func checkModels(_ route: ServerlessRenderRoute) async throws {
        for model in route.models {
            try await checkModel(model)
        }
    }

    func checkReadToken() async throws {
        let data = try await request(URL(string: "https://huggingface.co/api/whoami-v2")!, target: .tokenCheck)
        let auth = try JSONValue(parsing: data).objectValue?["auth"]?.objectValue?["accessToken"]?.objectValue
        let role = auth?["role"]?.stringValue
        let scopes = auth?["fineGrained"]?.objectValue
        let permissions = (scopes?["scoped"]?.arrayValue ?? []).flatMap {
            $0.objectValue?["permissions"]?.arrayValue ?? []
        } + (scopes?["global"]?.arrayValue ?? [])
        guard role == "read" || (role == "fineGrained" && !permissions.isEmpty &&
            permissions.allSatisfy { $0.stringValue?.hasSuffix(".read") == true }) else {
            throw StudioError
                .message("Use a separate Hugging Face read token. Publishing credentials stay on this Mac.")
        }
    }

    func checkModel(_ route: ServerlessRenderRoute) async throws {
        let asset: String
        if route == .ltx25 {
            guard let model = try LTXClip.template()["model"]?.objectValue,
                  let name = model["inputs"]?.objectValue?["unet_name"]?.stringValue, !route.revision.isEmpty else {
                throw StudioError.message(ServerlessRenderRoute.unavailable)
            }
            asset = "diffusion_models/" + name
        } else {
            asset = route == .performance ? "musetalkV15/musetalk.json" : "inventory.json"
        }
        let url = URL(string: "https://huggingface.co/\(route.repo)/resolve/\(route.revision)/\(asset)")!
        _ = try await request(url, method: "HEAD", target: .renderModel(route.repo, anonymous: token.isEmpty))
    }

    func resolve(
        _ digests: Set<String>,
        repositories: [String],
        origins: [HubArtifactOrigin] = [],
        allowMissing: Bool = false
    ) async throws -> [String: RenderHubFile] {
        var found: [String: RenderHubFile] = [:]
        var visited = Set<String>()
        let imported = Dictionary(origins.map { ($0.sha256, $0) }, uniquingKeysWith: { first, _ in first })
        let pinned = origins.map { ($0.kind == .dataset ? "datasets/" : "") + $0.repo + "@" + $0.commit }
        let client = HubClient(token: token, transport: transport)
        for raw in pinned + repositories where found.count < digests.count && visited.insert(raw).inserted {
            let pieces = raw.split(separator: "@", maxSplits: 1)
            let dataset = pieces.first?.hasPrefix("datasets/") == true
            let id = try RepoID(String((pieces.first ?? "").dropFirst(dataset ? 9 : 0)))
            guard id.namespace != nil else { throw StudioError.message("Enter a Hub repository as owner/name.") }
            let kind = dataset ? "datasets" : "models"
            let target = AccessTarget.repository(id: id.id, dataset: dataset)
            var url = URL(string: "https://huggingface.co/api/\(kind)/\(id.id)")!
            if pieces.count == 2 {
                guard pieces[1].wholeMatch(of: /[a-zA-Z0-9_.-]+/) != nil, !pieces[1].contains("..") else {
                    throw StudioError.message("Use a Hub commit SHA or branch name after @.")
                }
                url.append(path: "revision/\(pieces[1])")
            }
            url.append(queryItems: [URLQueryItem(name: "blobs", value: "true")])
            let info = try await JSONValue(parsing: request(url, target: target)).objectValue
            guard let revision = info?["sha"]?.stringValue, revision.wholeMatch(of: /[a-f0-9]{40}/) != nil,
                  let rows = info?["siblings"]?.arrayValue else {
                throw StudioError.message("Could not pin the Hub revision for \(id.id).")
            }
            for row in rows.compactMap(\.objectValue) {
                guard let sha = row["lfs"]?.objectValue?["sha256"]?.stringValue, digests.contains(sha),
                      found[sha] == nil, let bytes = row["size"]?.intValue, bytes > 0,
                      let path = row["rfilename"]?.stringValue,
                      !path.split(separator: "/").contains("..") else { continue }
                let kind: HubRepositoryKind = dataset ? .dataset : .model
                if let source = imported[sha] {
                    guard source.kind == kind, source.repo == id.id, source.path == path,
                          source.commit == revision else { continue }
                }
                let file = try client.downloadURL(repo: id, path: path, revision: revision, kind: kind)
                _ = try await request(file, method: "HEAD", target: target)
                found[sha] = RenderHubFile(url: file.absoluteString, sha256: sha, bytes: bytes)
            }
        }
        if !allowMissing, let missing = digests.subtracting(found.keys).sorted().first {
            throw StudioError
                .message("No matching Hub file for \(missing.prefix(12)). Check the selected builds and repositories, "
                    + "or check that the original file still exists on this Mac.")
        }
        return found
    }
}
