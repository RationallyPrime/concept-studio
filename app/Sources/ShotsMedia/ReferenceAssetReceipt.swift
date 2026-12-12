import ConceptCore
import Foundation

/// One emitted `.safetensors` artifact inside a `receipt.json` v1 file.
public struct ReferenceAssetArtifact: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case refpackVisual = "refpack_visual"
        case refpackAudio = "refpack_audio"
        case refmod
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
        case kind, path, format, target, tokens, bytes, sha256
        case relativePath = "relative_path"
        case formatVersion = "format_version"
        case entryCount = "entry_count"
        case entryKinds = "entry_kinds"
        case sizeBytes = "size_bytes"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        path = try c.decodeIfPresent(String.self, forKey: .path)
            ?? c.decode(String.self, forKey: .relativePath)
        format = try c.decodeIfPresent(String.self, forKey: .format)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion)
        target = try c.decodeIfPresent(String.self, forKey: .target)
        entryCount = try c.decodeIfPresent(Int.self, forKey: .entryCount) ?? 1
        entryKinds = try c.decodeIfPresent([ReferenceMediaKind].self, forKey: .entryKinds) ?? []
        tokens = try c.decodeIfPresent(Int.self, forKey: .tokens) ?? 0
        sizeBytes = try c.decodeIfPresent(Int.self, forKey: .sizeBytes)
            ?? c.decodeIfPresent(Int.self, forKey: .bytes) ?? 0
        sha256 = try c.decodeIfPresent(String.self, forKey: .sha256) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(path, forKey: .path)
        try c.encodeIfPresent(format, forKey: .format)
        try c.encodeIfPresent(formatVersion, forKey: .formatVersion)
        try c.encodeIfPresent(target, forKey: .target)
        try c.encode(entryCount, forKey: .entryCount)
        try c.encode(entryKinds, forKey: .entryKinds)
        try c.encode(tokens, forKey: .tokens)
        try c.encode(sizeBytes, forKey: .sizeBytes)
        try c.encode(sha256, forKey: .sha256)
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
    public var visualTokensRefPack: Int
    public var visualTokensRefMod: Int
    public var audioTokens: Int
    public var previewPath: String?
    public var artifacts: [ReferenceAssetArtifact]
    public var warnings: [String]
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
        visualTokensRefPack: Int = 0,
        visualTokensRefMod: Int = 0,
        audioTokens: Int = 0,
        previewPath: String? = nil,
        artifacts: [ReferenceAssetArtifact] = [],
        warnings: [String] = [],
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
        self.visualTokensRefPack = visualTokensRefPack
        self.visualTokensRefMod = visualTokensRefMod
        self.audioTokens = audioTokens
        self.previewPath = previewPath
        self.artifacts = artifacts
        self.warnings = warnings
        self.createdAt = createdAt
        self.hubSources = hubSources
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case slug, name, trigger, role, description, artifacts, warnings
        case conceptType = "concept_type"
        case modelFamily = "model_family"
        case previewPath = "preview_path"
        case visualTokensRefPack = "visual_tokens_refpack"
        case visualTokensRefMod = "visual_tokens_refmod"
        case audioTokens = "audio_tokens"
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
        visualTokensRefPack = try c.decodeIfPresent(Int.self, forKey: .visualTokensRefPack) ?? 0
        visualTokensRefMod = try c.decodeIfPresent(Int.self, forKey: .visualTokensRefMod) ?? 0
        audioTokens = try c.decodeIfPresent(Int.self, forKey: .audioTokens) ?? 0
        previewPath = try c.decodeIfPresent(String.self, forKey: .previewPath)
        artifacts = try c.decodeIfPresent([ReferenceAssetArtifact].self, forKey: .artifacts) ?? []
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings) ?? []
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        hubSources = try c.decodeIfPresent([HubArtifactOrigin].self, forKey: .hubSources)
    }
}
