import Foundation
import ShotsMedia

// MARK: - Wire Contract (podagent build-reference-asset)

struct ReferenceAssetManifestSource: Codable, Equatable, Sendable {
    let filename: String
    let kind: RefPackMediaKind
    var maskFilename: String?
    var originalName: String?

    enum CodingKeys: String, CodingKey {
        case filename, kind
        case maskFilename = "mask_filename"
        case originalName = "original_name"
    }
}

struct ReferenceAssetManifest: Codable, Equatable, Sendable {
    var schemaVersion = 1
    let slug: String
    let name: String
    var trigger: String?
    var role: RefPackRole
    var conceptType: String
    var description = ""
    let formats: [String]
    let referenceMegapixels: Double
    var refModResolution = H3ReferenceBudget.shared.refmodResolution
    var refModMaxTokens = H3ReferenceBudget.shared.refmodMaxTokens
    var refModBudgetPolicy: RefModBudgetPolicy = .error
    var refModBackgroundRetention = 0.0
    let videoFramePolicy: RefPackVideoFramePolicy
    var sources: [ReferenceAssetManifestSource]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case slug, name, trigger, role
        case conceptType = "concept_type"
        case description, formats
        case referenceMegapixels = "reference_megapixels"
        case refModResolution = "refmod_resolution"
        case refModMaxTokens = "refmod_max_tokens"
        case refModBudgetPolicy = "refmod_budget_policy"
        case refModBackgroundRetention = "refmod_background_retention"
        case videoFramePolicy = "video_frame_policy"
        case sources
    }
}

struct ReferenceAssetReceiptSource: Equatable, Sendable {
    var filename: String
    var originalName: String?
    let kind: RefPackMediaKind
    var masked = false
    var sha256 = ""
    var refpackWidth: Int?
    var refpackHeight: Int?
    var refpackFrames: Int?
    var refpackLatentShape: [Int]?
    var refmodLatentShape: [Int]?
    var durationSeconds: Double?
    var sampleRate: Int?
    var tokensRefpack = 0
    var tokensRefmod = 0

    enum CodingKeys: String, CodingKey {
        case filename, kind, masked, sha256
        case originalName = "original_name"
        case refpackWidth = "refpack_width"
        case refpackHeight = "refpack_height"
        case refpackFrames = "refpack_frames"
        case refpackLatentShape = "refpack_latent_shape"
        case refmodLatentShape = "refmod_latent_shape"
        case durationSeconds = "duration_seconds"
        case sampleRate = "sample_rate"
        case tokensRefpack = "tokens_refpack"
        case tokensRefmod = "tokens_refmod"
    }
}

extension ReferenceAssetReceiptSource: Codable {
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        filename = try box.decode(String.self, forKey: .filename)
        originalName = try box.decodeIfPresent(String.self, forKey: .originalName)
        kind = try box.decode(RefPackMediaKind.self, forKey: .kind)
        masked = try box.decodeIfPresent(Bool.self, forKey: .masked) ?? false
        sha256 = try box.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        refpackWidth = try box.decodeIfPresent(Int.self, forKey: .refpackWidth)
        refpackHeight = try box.decodeIfPresent(Int.self, forKey: .refpackHeight)
        refpackFrames = try box.decodeIfPresent(Int.self, forKey: .refpackFrames)
        refpackLatentShape = try box.decodeIfPresent([Int].self, forKey: .refpackLatentShape)
        refmodLatentShape = try box.decodeIfPresent([Int].self, forKey: .refmodLatentShape)
        durationSeconds = try box.decodeIfPresent(Double.self, forKey: .durationSeconds)
        sampleRate = try box.decodeIfPresent(Int.self, forKey: .sampleRate)
        tokensRefpack = try box.decodeIfPresent(Int.self, forKey: .tokensRefpack) ?? 0
        tokensRefmod = try box.decodeIfPresent(Int.self, forKey: .tokensRefmod) ?? 0
    }
}

struct ReferenceAssetArtifact: Equatable, Sendable {
    static let kindRefPackVisual = "refpack_visual"
    static let kindRefPackAudio = "refpack_audio"
    static let kindRefMod = "refmod"

    let kind: String
    let path: String
    var format = ""
    var formatVersion = 1
    var target = "h3"
    var entryCount = 0
    var entryKinds: [RefPackMediaKind] = []
    var tokens = 0
    var sizeBytes = 0
    var sha256 = ""

    enum CodingKeys: String, CodingKey {
        case kind, path, format, target, tokens, sha256
        case formatVersion = "format_version"
        case entryCount = "entry_count"
        case entryKinds = "entry_kinds"
        case sizeBytes = "size_bytes"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case relativePath = "relative_path"
        case bytes
    }
}

extension ReferenceAssetArtifact: Codable {
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        kind = try box.decode(String.self, forKey: .kind)
        if let value = try box.decodeIfPresent(String.self, forKey: .path) {
            path = value
        } else {
            path = try legacy.decode(String.self, forKey: .relativePath)
        }
        format = try box.decodeIfPresent(String.self, forKey: .format) ?? ""
        formatVersion = try box.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 1
        target = try box.decodeIfPresent(String.self, forKey: .target) ?? "h3"
        entryCount = try box.decodeIfPresent(Int.self, forKey: .entryCount) ?? 0
        entryKinds = try box.decodeIfPresent([RefPackMediaKind].self, forKey: .entryKinds) ?? []
        tokens = try box.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
        sizeBytes = try box.decodeIfPresent(Int.self, forKey: .sizeBytes)
            ?? legacy.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
        sha256 = try box.decodeIfPresent(String.self, forKey: .sha256) ?? ""
    }
}

struct ReferenceAssetReceipt: Equatable, Sendable {
    var schemaVersion = 1
    let slug: String
    var name: String
    var trigger: String?
    var role: RefPackRole
    var conceptType: String
    var description = ""
    var modelFamily = "minimax-h3"
    var vaeSourceRepo = "Comfy-Org/MiniMax-H3"
    var vaeSourceRevision = ""
    var serverlessWorkerImage: String?
    var videoVAEFile: String?
    var audioVAEFile: String?
    var referenceMegapixels = ConceptReferenceConfig.defaultReferenceMegapixels
    var refModResolution = H3ReferenceBudget.shared.refmodResolution
    var refModMaxTokens: Int?
    var videoFramePolicy: RefPackVideoFramePolicy?
    var refModMasked = false
    var refModBackgroundRetention = 0.0
    var visualTokensRefpack = 0
    var visualTokensRefmod = 0
    var audioTokens = 0
    var previewPath: String? = "preview.png"
    var sources: [ReferenceAssetReceiptSource] = []
    var artifacts: [ReferenceAssetArtifact] = []
    var warnings: [String] = []
    var createdAt = ""

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case slug, name, trigger, role, description, sources, artifacts, warnings
        case conceptType = "concept_type"
        case modelFamily = "model_family"
        case vaeSourceRepo = "vae_source_repo"
        case vaeSourceRevision = "vae_source_revision"
        case serverlessWorkerImage = "serverless_worker_image"
        case videoVAEFile = "video_vae_file"
        case audioVAEFile = "audio_vae_file"
        case referenceMegapixels = "reference_megapixels"
        case refModResolution = "refmod_resolution"
        case refModMaxTokens = "refmod_max_tokens"
        case videoFramePolicy = "video_frame_policy"
        case refModMasked = "refmod_masked"
        case refModBackgroundRetention = "refmod_background_retention"
        case visualTokensRefpack = "visual_tokens_refpack"
        case visualTokensRefmod = "visual_tokens_refmod"
        case audioTokens = "audio_tokens"
        case previewPath = "preview_path"
        case createdAt = "created_at"
    }
}

extension ReferenceAssetReceipt: Codable {
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try box.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        slug = try box.decode(String.self, forKey: .slug)
        name = try box.decodeIfPresent(String.self, forKey: .name) ?? slug
        trigger = try box.decodeIfPresent(String.self, forKey: .trigger)
        role = try box.decodeIfPresent(RefPackRole.self, forKey: .role) ?? .subject
        conceptType = try box.decodeIfPresent(String.self, forKey: .conceptType) ?? role.refModConceptType
        description = try box.decodeIfPresent(String.self, forKey: .description) ?? ""
        modelFamily = try box.decodeIfPresent(String.self, forKey: .modelFamily) ?? "minimax-h3"
        vaeSourceRepo = try box.decodeIfPresent(String.self, forKey: .vaeSourceRepo) ?? ""
        vaeSourceRevision = try box.decodeIfPresent(String.self, forKey: .vaeSourceRevision) ?? ""
        serverlessWorkerImage = try box.decodeIfPresent(String.self, forKey: .serverlessWorkerImage)
        videoVAEFile = try box.decodeIfPresent(String.self, forKey: .videoVAEFile)
        audioVAEFile = try box.decodeIfPresent(String.self, forKey: .audioVAEFile)
        referenceMegapixels = try box.decodeIfPresent(Double.self, forKey: .referenceMegapixels)
            ?? ConceptReferenceConfig.defaultReferenceMegapixels
        refModResolution = try box.decodeIfPresent(Int.self, forKey: .refModResolution)
            ?? H3ReferenceBudget.shared.refmodResolution
        refModMaxTokens = try box.decodeIfPresent(Int.self, forKey: .refModMaxTokens)
        videoFramePolicy = try box.decodeIfPresent(RefPackVideoFramePolicy.self, forKey: .videoFramePolicy)
        refModMasked = try box.decodeIfPresent(Bool.self, forKey: .refModMasked) ?? false
        refModBackgroundRetention = try box.decodeIfPresent(Double.self, forKey: .refModBackgroundRetention) ?? 0
        visualTokensRefpack = try box.decodeIfPresent(Int.self, forKey: .visualTokensRefpack) ?? 0
        visualTokensRefmod = try box.decodeIfPresent(Int.self, forKey: .visualTokensRefmod) ?? 0
        audioTokens = try box.decodeIfPresent(Int.self, forKey: .audioTokens) ?? 0
        previewPath = try box.decodeIfPresent(String.self, forKey: .previewPath)
        sources = try box.decodeIfPresent([ReferenceAssetReceiptSource].self, forKey: .sources) ?? []
        artifacts = try box.decodeIfPresent([ReferenceAssetArtifact].self, forKey: .artifacts) ?? []
        warnings = try box.decodeIfPresent([String].self, forKey: .warnings) ?? []
        createdAt = try box.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }
}
