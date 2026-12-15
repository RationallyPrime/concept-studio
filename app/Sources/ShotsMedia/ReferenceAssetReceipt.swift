import ConceptCore
import Foundation

public enum RefPackVideoFramePolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case padFinalFrame = "pad final frame"
    case trimTail = "trim tail"

    public var id: String {
        rawValue
    }
}

public struct ReferenceAssetReceiptSource: Equatable, Sendable {
    public var filename: String
    public var originalName: String?
    public let kind: ReferenceMediaKind
    public var sha256 = ""
    public var refpackWidth: Int?
    public var refpackHeight: Int?
    public var refpackFrames: Int?
    public var refpackLatentShape: [Int]?
    public var durationSeconds: Double?
    public var sampleRate: Int?
    public var tokensRefpack = 0

    public init(
        filename: String, originalName: String? = nil, kind: ReferenceMediaKind, sha256: String = "",
        refpackWidth: Int? = nil, refpackHeight: Int? = nil, refpackFrames: Int? = nil,
        refpackLatentShape: [Int]? = nil, durationSeconds: Double? = nil, sampleRate: Int? = nil, tokensRefpack: Int = 0
    ) {
        self.filename = filename
        self.originalName = originalName
        self.kind = kind
        self.sha256 = sha256
        self.refpackWidth = refpackWidth
        self.refpackHeight = refpackHeight
        self.refpackFrames = refpackFrames
        self.refpackLatentShape = refpackLatentShape
        self.durationSeconds = durationSeconds
        self.sampleRate = sampleRate
        self.tokensRefpack = tokensRefpack
    }

    enum CodingKeys: String, CodingKey {
        case filename, kind, sha256
        case originalName = "original_name"
        case refpackWidth = "refpack_width"
        case refpackHeight = "refpack_height"
        case refpackFrames = "refpack_frames"
        case refpackLatentShape = "refpack_latent_shape"
        case durationSeconds = "duration_seconds"
        case sampleRate = "sample_rate"
        case tokensRefpack = "tokens_refpack"
    }
}

extension ReferenceAssetReceiptSource: Codable {
    public init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        filename = try box.decode(String.self, forKey: .filename)
        originalName = try box.decodeIfPresent(String.self, forKey: .originalName)
        kind = try box.decode(ReferenceMediaKind.self, forKey: .kind)
        sha256 = try box.decodeIfPresent(String.self, forKey: .sha256) ?? ""
        refpackWidth = try box.decodeIfPresent(Int.self, forKey: .refpackWidth)
        refpackHeight = try box.decodeIfPresent(Int.self, forKey: .refpackHeight)
        refpackFrames = try box.decodeIfPresent(Int.self, forKey: .refpackFrames)
        refpackLatentShape = try box.decodeIfPresent([Int].self, forKey: .refpackLatentShape)
        durationSeconds = try box.decodeIfPresent(Double.self, forKey: .durationSeconds)
        sampleRate = try box.decodeIfPresent(Int.self, forKey: .sampleRate)
        tokensRefpack = try box.decodeIfPresent(Int.self, forKey: .tokensRefpack) ?? 0
    }
}

/// One emitted `.safetensors` artifact inside a `receipt.json` v1 file.
public struct ReferenceAssetArtifact: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case refpackVisual = "refpack_visual"
        case refpackAudio = "refpack_audio"
    }

    public var kind: Kind
    public var path: String
    public var format: String?
    public var formatVersion: Int?
    public var target: String?
    public var entryCount: Int
    public var entryKinds: [ReferenceMediaKind]
    public var tokens: Int
    public var sizeBytes: Int
    public var sha256: String

    public init(
        kind: Kind,
        path: String,
        format: String? = nil,
        formatVersion: Int? = nil,
        target: String? = nil,
        entryCount: Int = 1,
        entryKinds: [ReferenceMediaKind] = [],
        tokens: Int = 0,
        sizeBytes: Int = 0,
        sha256: String = ""
    ) {
        self.kind = kind
        self.path = path
        self.format = format
        self.formatVersion = formatVersion
        self.target = target
        self.entryCount = entryCount
        self.entryKinds = entryKinds
        self.tokens = tokens
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
    }

    private enum CodingKeys: String, CodingKey {
        case kind, path, format, target, tokens, sha256
        case formatVersion = "format_version"
        case entryCount = "entry_count"
        case entryKinds = "entry_kinds"
        case sizeBytes = "size_bytes"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        path = try c.decode(String.self, forKey: .path)
        format = try c.decodeIfPresent(String.self, forKey: .format)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        entryCount = try c.decodeIfPresent(Int.self, forKey: .entryCount) ?? 1
        entryKinds = try c.decodeIfPresent([ReferenceMediaKind].self, forKey: .entryKinds) ?? []
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
        sizeBytes = try c.decodeIfPresent(Int.self, forKey: .sizeBytes) ?? 0
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
    }
}

/// Canonical `receipt.json` v1 written by `podagent`'s `build-reference-asset` service.
public struct ReferenceAssetReceipt: Codable, Sendable, Equatable {
    public static let supportedSchemaVersion = 1
    public typealias Artifact = ReferenceAssetArtifact
    public typealias ArtifactKind = ReferenceAssetArtifact.Kind

    public var schemaVersion: Int
    public var slug: String
    public var name: String
    public var trigger: String?
    public var role: ReferenceAssetRole
    public var conceptType: String?
    public var description: String
    public var modelFamily: String?
    public var vaeSourceRepo: String
    public var vaeSourceRevision: String
    public var serverlessWorkerImage: String?
    public var videoVAEFile: String?
    public var audioVAEFile: String?
    public var referenceMegapixels: Double?
    public var videoFramePolicy: RefPackVideoFramePolicy?
    public var visualTokensRefPack: Int
    public var audioTokens: Int
    public var previewPath: String?
    public var sources: [ReferenceAssetReceiptSource]
    public var artifacts: [ReferenceAssetArtifact]
    public var createdAt: String?
    public var hubSources: [HubArtifactOrigin]?

    public init(
        schemaVersion: Int = ReferenceAssetReceipt.supportedSchemaVersion,
        slug: String,
        name: String,
        trigger: String? = nil,
        role: ReferenceAssetRole,
        conceptType: String? = nil,
        description: String = "",
        modelFamily: String? = "minimax-h3",
        vaeSourceRepo: String = "",
        vaeSourceRevision: String = "",
        serverlessWorkerImage: String? = nil,
        videoVAEFile: String? = nil,
        audioVAEFile: String? = nil,
        referenceMegapixels: Double? = nil,
        videoFramePolicy: RefPackVideoFramePolicy? = nil,
        visualTokensRefPack: Int = 0,
        audioTokens: Int = 0,
        previewPath: String? = nil,
        sources: [ReferenceAssetReceiptSource] = [],
        artifacts: [ReferenceAssetArtifact] = [],
        createdAt: String? = nil,
        hubSources: [HubArtifactOrigin]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.slug = slug
        self.name = name
        self.trigger = trigger
        self.role = role
        self.conceptType = conceptType
        self.description = description
        self.modelFamily = modelFamily
        self.vaeSourceRepo = vaeSourceRepo
        self.vaeSourceRevision = vaeSourceRevision
        self.serverlessWorkerImage = serverlessWorkerImage
        self.videoVAEFile = videoVAEFile
        self.audioVAEFile = audioVAEFile
        self.referenceMegapixels = referenceMegapixels
        self.videoFramePolicy = videoFramePolicy
        self.visualTokensRefPack = visualTokensRefPack
        self.audioTokens = audioTokens
        self.previewPath = previewPath
        self.sources = sources
        self.artifacts = artifacts
        self.createdAt = createdAt
        self.hubSources = hubSources
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case slug, name, trigger, role, description, artifacts
        case conceptType = "concept_type"
        case modelFamily = "model_family"
        case previewPath = "preview_path"
        case vaeSourceRepo = "vae_source_repo"
        case vaeSourceRevision = "vae_source_revision"
        case serverlessWorkerImage = "serverless_worker_image"
        case videoVAEFile = "video_vae_file"
        case audioVAEFile = "audio_vae_file"
        case referenceMegapixels = "reference_megapixels"
        case videoFramePolicy = "video_frame_policy"
        case visualTokensRefPack = "visual_tokens_refpack"
        case audioTokens = "audio_tokens"
        case sources
        case createdAt = "created_at"
        case hubSources = "hub_sources"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        slug = try c.decode(String.self, forKey: .slug)
        name = try c.decode(String.self, forKey: .name)
        trigger = try c.decodeIfPresent(String.self, forKey: .trigger)
        role = try c.decode(ReferenceAssetRole.self, forKey: .role)
        conceptType = try c.decodeIfPresent(String.self, forKey: .conceptType)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        modelFamily = try c.decodeIfPresent(String.self, forKey: .modelFamily)
        vaeSourceRepo = try c.decodeIfPresent(String.self, forKey: .vaeSourceRepo) ?? ""
        vaeSourceRevision = try c.decodeIfPresent(String.self, forKey: .vaeSourceRevision) ?? ""
        serverlessWorkerImage = try c.decodeIfPresent(String.self, forKey: .serverlessWorkerImage)
        videoVAEFile = try c.decodeIfPresent(String.self, forKey: .videoVAEFile)
        audioVAEFile = try c.decodeIfPresent(String.self, forKey: .audioVAEFile)
        referenceMegapixels = try c.decodeIfPresent(Double.self, forKey: .referenceMegapixels)
        videoFramePolicy = try c.decodeIfPresent(RefPackVideoFramePolicy.self, forKey: .videoFramePolicy)
        visualTokensRefPack = try c.decodeIfPresent(Int.self, forKey: .visualTokensRefPack) ?? 0
        audioTokens = try c.decodeIfPresent(Int.self, forKey: .audioTokens) ?? 0
        previewPath = try c.decodeIfPresent(String.self, forKey: .previewPath)
        sources = try c.decodeIfPresent([ReferenceAssetReceiptSource].self, forKey: .sources) ?? []
        artifacts = try c.decodeIfPresent([ReferenceAssetArtifact].self, forKey: .artifacts) ?? []
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        hubSources = try c.decodeIfPresent([HubArtifactOrigin].self, forKey: .hubSources)
    }
}
