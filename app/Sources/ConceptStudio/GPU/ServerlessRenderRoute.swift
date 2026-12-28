import ConceptCore
import Foundation
import PrevisCore

/// The two H3 queues keep their existing names, model pins and saved endpoint keys.
/// LTX uses a separate worker. Each queue pins its tested worker by digest.
enum ServerlessRenderRoute: Hashable, CaseIterable {
    /// Release pin for the isolated H3 Image stills worker. Stays `nil` until live-screened;
    /// dev/screening runs can supply all required fields via `CONCEPT_STUDIO_H3_STILL_*` env vars.
    struct H3ImageServerlessPin: Equatable, Sendable {
        static let defaultRepo = "RationallyPrime/Minimax-H3-Image-Serverless"
        /// Intentionally nil until the live-screened image, model revision and inventory pin land.
        static let released: Self? = nil

        let image: String
        let repo: String
        let revision: String
        let inventorySHA256: String

        init?(image: String, repo: String = Self.defaultRepo, revision: String, inventorySHA256: String) {
            let trimmedImage = image.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRevision = revision.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedInventory = inventorySHA256.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedImage.wholeMatch(of: /[^@]+@sha256:[a-f0-9]{64}/) != nil,
                  trimmedRepo.wholeMatch(of: /[\w.-]+\/[\w.-]+/) != nil,
                  trimmedRevision.wholeMatch(of: /[a-f0-9]{40}/) != nil,
                  trimmedInventory.wholeMatch(of: /[a-f0-9]{64}/) != nil else {
                return nil
            }
            self.image = trimmedImage
            self.repo = trimmedRepo
            self.revision = trimmedRevision
            self.inventorySHA256 = trimmedInventory
        }

        static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self? {
            if let released { return released }
            guard let image = environment["CONCEPT_STUDIO_H3_STILL_WORKER_IMAGE"],
                  let revision = environment["CONCEPT_STUDIO_H3_STILL_MODEL_REVISION"],
                  let inventory = environment["CONCEPT_STUDIO_H3_STILL_INVENTORY_SHA256"] else {
                return nil
            }
            let repo = environment["CONCEPT_STUDIO_H3_STILL_MODEL_REPO"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Self(
                image: image,
                repo: repo?.isEmpty == false ? repo! : Self.defaultRepo,
                revision: revision,
                inventorySHA256: inventory
            )
        }
    }

    case h3(H3VideoVariant)
    case nativeH3, h3Encoder, h3Renderer
    case h3Image
    case ltx25

    static let fl2va = Self.h3(.fl2va)
    static let ref2va = Self.h3(.ref2va)
    static let allCases = H3VideoVariant.allCases.map(Self.h3) + [.nativeH3, .h3Encoder, .h3Renderer, .h3Image, .ltx25]
    static var currentH3ImagePin: H3ImageServerlessPin? {
        H3ImageServerlessPin.current()
    }

    static let h3ImageUnavailable = "This build has no verified H3 Image serverless worker yet."
    static let ltxImage: String? =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:ltx-serverless-20261216-18ed170419"
            + "@sha256:7f84c4b529c48f1c64075ed0b0b2032f580c6af960dfbcac0a5b05d47d612834"
    static let unsupportedLTX = "Use one LTX clip or draft without a latent "
        + "and with at most one Hub identity adapter."
    static let unavailable = "This build has no verified LTX-2.5 worker. Use an LTX pod."
    private static let ltx = ModelTable.shared.row(id: ShotRenderModel.ltx25.rawValue)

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
        case .h3, .h3Image, .ltx25: nil
        }
    }

    var rawValue: String {
        if let previousNativeQueue { return previousNativeQueue + "-lean" }
        if case let .h3(variant) = self { return variant.rawValue }
        if self == .h3Image { return "h3-image" }
        return ShotRenderModel.ltx25.rawValue
    }

    var title: String {
        switch self {
        case .h3Encoder: "Prepare Ref2VA · RTX 4090"
        case .h3Renderer: "Render Ref2VA · RTX 5090"
        case .nativeH3: "Native Ref2VA · RTX 5090"
        case .h3Image: "H3 Image"
        case let .h3(variant): variant.title
        case .ltx25: ShotRenderModel.ltx25.title
        }
    }

    var repo: String {
        repo(h3ImagePin: Self.currentH3ImagePin)
    }

    func repo(h3ImagePin: H3ImageServerlessPin?) -> String {
        switch self {
        case .nativeH3: "RationallyPrime/h3-native-ref2va-v2-int8"
        case .h3Encoder: "RationallyPrime/h3-native-qwen-encoder-nvfp4"
        case .h3Renderer: "RationallyPrime/h3-native-ref2va-v2-renderer-int8"
        case .h3Image: h3ImagePin?.repo ?? H3ImageServerlessPin.defaultRepo
        case .ltx25: Self.ltx?.modelRef ?? ""
        case .h3: H3VideoVariant.repo
        }
    }

    var modelPageURL: URL {
        URL(string: "https://huggingface.co/" + repo)!
    }

    var revision: String {
        revision(h3ImagePin: Self.currentH3ImagePin)
    }

    func revision(h3ImagePin: H3ImageServerlessPin?) -> String {
        switch self {
        case .nativeH3: "7d5c0838587ae55d44e61c91244103015f81550e"
        case .h3Encoder: "af6abeda1bd54b2711925ac7585406d89c3965f1"
        case .h3Renderer: "d877fbd39f3897c3f05aa0f573a7913358cc2ce6"
        case .h3Image: h3ImagePin?.revision ?? ""
        case let .h3(variant): variant.revision
        case .ltx25: Self.ltx?.source.revision ?? ""
        }
    }

    var name: String {
        "concept-studio-" + rawValue
    }

    var reference: String {
        reference(h3ImagePin: Self.currentH3ImagePin)
    }

    func reference(h3ImagePin: H3ImageServerlessPin?) -> String {
        "https://huggingface.co/\(repo(h3ImagePin: h3ImagePin)):\(revision(h3ImagePin: h3ImagePin))"
    }

    var pool: String {
        self == .h3Encoder ? "ADA_24" : isNative ? "ADA_32_PRO" : H3VideoVariant.pool
    }

    var timeout: TimeInterval {
        if self == .h3Image { return 600 }
        return self == .h3Encoder ? 330 : isNative ? 1150 : H3VideoVariant.timeout
    }

    var maximumRate: Double {
        self == .h3Encoder ? 1.34 : isNative ? 2 : H3VideoVariant.maximumRate
    }

    var environment: JSONObject {
        environment(h3ImagePin: Self.currentH3ImagePin)
    }

    func environment(h3ImagePin: H3ImageServerlessPin?) -> JSONObject {
        if isNative {
            var env: JSONObject = [
                "HF_TOKEN": .string(PodSecrets.reference(H3VideoVariant.secret)),
                "RENDER_TIMEOUT_SECONDS": .string(String(Int(timeout) - 70)),
            ]
            if self == .h3Encoder { env["H3_ROLE"] = .string("encoder") }
            if self == .h3Renderer { env["H3_ROLE"] = .string("renderer") }
            return env
        }
        if self == .h3Image {
            return [
                "HF_TOKEN": .string(PodSecrets.reference(H3VideoVariant.secret)),
                "STILL_MODEL_REPO": .string(repo(h3ImagePin: h3ImagePin)),
                "RENDER_REVISION": .string(revision(h3ImagePin: h3ImagePin)),
                "RENDER_INVENTORY_SHA256": .string(h3ImagePin?.inventorySHA256 ?? ""),
                "RENDER_TIMEOUT_SECONDS": .string(String(Int(timeout) - 80)),
            ]
        }
        var values: JSONObject = [
            "HF_TOKEN": .string(PodSecrets.reference(H3VideoVariant.secret)),
            "RENDER_REVISION": .string(revision),
            "RENDER_TIMEOUT_SECONDS": .string(String(Int(H3VideoVariant.timeout) - 80)),
        ]
        if case let .h3(variant) = self {
            values["RENDER_INVENTORY_SHA256"] = .string(variant == .fl2va
                ? "189b04087306fb098a6fcc6a4336ccea6c659f705f426a16fa7b2534c5202951"
                : "d856fa4ec17526c96b51cbddf656247388eff09011ecd836d3be374eeea6a042")
        }
        return values
    }

    func image(
        ltxImage: String? = Self.ltxImage,
        h3ImagePin: H3ImageServerlessPin? = Self.currentH3ImagePin
    ) throws -> String {
        if self == .h3Encoder {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-encoder-d4114b03a640"
                + "@sha256:d4114b03a6401b9ae1c3e3844ac0da289dd66b2d64b8f88716d39d72d3cb39d3"
        }
        if self == .h3Renderer {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-renderer-870f0db88b7c"
                + "@sha256:870f0db88b7c27b9b05be1d2fec65b32b51b2d545bcf03f8cd8bb925006e7b85"
        }
        if self == .nativeH3 {
            return "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-combined-7146b7b29507"
                + "@sha256:7146b7b29507bc37c9ee825802a5ef7a154077f7d0fcec9de0ca136c18860fc2"
        }
        if self == .h3Image {
            guard let pin = h3ImagePin else { throw StudioError.message(Self.h3ImageUnavailable) }
            return pin.image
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
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:render-serverless-20261216-18ed170419"
            + "@sha256:980291324d9d57987491cc7233eea7a5278b900f6a6f47ce47f71264619d465d"
    static let repo = "RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned"
    static let modelPageURL = URL(string: "https://huggingface.co/" + repo)!
    static let tokenSettingsURL = URL(string: "https://huggingface.co/settings/tokens")!
    static let pool = "BLACKWELL_96"
    static let timeout: TimeInterval = 900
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

/// A resolved file is recorded on the take. Never follow a moving Hub branch during rendering.
struct RenderHubFile: Codable, Equatable, Sendable {
    let url: String
    let sha256: String
    let bytes: Int

    var value: JSONValue {
        .object(["url": .string(url), "sha256": .string(sha256), "bytes": .int(bytes)])
    }
}

struct RenderHub {
    let token: String
    let transport: any HTTPTransport

    private enum AccessTarget {
        case tokenCheck
        case renderModel(String)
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
            case let .renderModel(repo):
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
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Hub file HEADs redirect to signed storage. Credential-bearing API requests stay on the API host.
        let client = method == "HEAD" ? transport : transport.refusingRedirects()
        let response = try await client.send(request)
        guard (200 ..< 300).contains(response.status) else {
            throw target.failure(status: response.status)
        }
        return response.body
    }

    func checkAccess(
        _ route: ServerlessRenderRoute,
        h3ImagePin: ServerlessRenderRoute.H3ImageServerlessPin? = ServerlessRenderRoute.currentH3ImagePin
    ) async throws {
        try await checkReadToken()
        try await checkModel(route, h3ImagePin: h3ImagePin)
        if route == .h3Renderer { try await checkModel(.h3Encoder) }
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

    func checkModel(
        _ route: ServerlessRenderRoute,
        h3ImagePin: ServerlessRenderRoute.H3ImageServerlessPin? = ServerlessRenderRoute.currentH3ImagePin
    ) async throws {
        let asset: String
        let repo = route.repo(h3ImagePin: h3ImagePin)
        let revision = route.revision(h3ImagePin: h3ImagePin)
        if route == .ltx25 {
            guard let model = try LTXClip.template()["model"]?.objectValue,
                  let name = model["inputs"]?.objectValue?["unet_name"]?.stringValue, !revision.isEmpty else {
                throw StudioError.message(ServerlessRenderRoute.unavailable)
            }
            asset = "diffusion_models/" + name
        } else {
            if route == .h3Image, revision.isEmpty {
                throw StudioError.message(ServerlessRenderRoute.h3ImageUnavailable)
            }
            asset = "inventory.json"
        }
        let url = URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(asset)")!
        _ = try await request(url, method: "HEAD", target: .renderModel(repo))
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
                    + "or rent a render GPU in Compute to use files that are only on this Mac.")
        }
        return found
    }
}

extension RunPodServerless.Endpoint {
    var queueURL: URL {
        URL(string: "https://api.runpod.ai/v2")!.appendingPathComponent(endpointID)
    }
}

extension GPUWorkspace {
    var renderTokenKey: String {
        "\(H3VideoVariant.secret).\(runpodKeyFingerprint)"
    }

    func renderEndpointKey(_ route: ServerlessRenderRoute, name: String? = nil, revision: String? = nil) -> String {
        "ConceptStudio.render.\(runpodKeyFingerprint).\(name ?? route.rawValue).\(revision ?? route.revision)"
    }

    func renderEndpoint(_ route: ServerlessRenderRoute, revision: String? = nil) -> RunPodServerless.Endpoint? {
        savedRenderEndpoint(renderEndpointKey(route, revision: revision))
    }

    private func savedRenderEndpoint(_ key: String) -> RunPodServerless.Endpoint? {
        preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: $0) }
    }

    /// Earlier queues remain available only to recover a job saved on this account.
    func receiptEndpoint(
        _ url: URL?, route: ServerlessRenderRoute? = nil, revision: String? = nil
    ) -> RunPodServerless.Endpoint? {
        guard let url else { return nil }
        for candidate in route.map({ [$0] }) ?? ServerlessRenderRoute.allCases {
            if let current = renderEndpoint(candidate, revision: candidate == .h3Image ? revision : nil),
               current.queueURL == url { return current }
            if candidate == .h3Image {
                let prefix = "ConceptStudio.render.\(runpodKeyFingerprint).\(candidate.rawValue)."
                for key in preferences.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                    if let saved = savedRenderEndpoint(key), saved.queueURL == url { return saved }
                }
            }
            guard let previous = candidate.previousNativeQueue else { continue }
            let previousKey = renderEndpointKey(candidate, name: previous)
            if let saved = savedRenderEndpoint(previousKey), saved.queueURL == url { return saved }
            guard candidate == .h3Encoder || candidate == .h3Renderer else { continue }
            let prior = candidate == .h3Encoder ? "native-h3-encoder-4090" : "native-h3-renderer-5090"
            let key = renderEndpointKey(.nativeH3, name: prior)
            if let saved = savedRenderEndpoint(key), saved.queueURL == url { return saved }
        }
        return nil
    }
}
