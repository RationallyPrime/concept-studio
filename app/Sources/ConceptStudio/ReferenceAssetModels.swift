import ConceptCore
import Foundation

enum RefPackMediaKind: String, Codable, Equatable, Hashable, Sendable {
    case image, video, audio
}

enum RefPackRole: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case character, subject, outfit, location, item, motion, video, style, audio, reference

    var id: String {
        rawValue
    }

    static let conceptPickerCases: [RefPackRole] = [
        .character, .subject, .outfit, .location, .item, .motion, .style, .audio, .reference,
    ]

    static func defaultRole(for target: TargetConcept) -> RefPackRole {
        switch target {
        case .facialIdentity, .fullIdentity: .character
        case .characterDesign, .custom: .subject
        case .object: .item
        case .style: .style
        case .motion: .motion
        }
    }

    var title: String {
        switch self {
        case .character: "Character (human)"
        case .subject: "Subject (creature / non-human)"
        case .outfit: "Outfit"
        case .location: "Location"
        case .item: "Item"
        case .motion: "Motion"
        case .video: "Video"
        case .style: "Style"
        case .audio: "Audio"
        case .reference: "Generic reference"
        }
    }

    var shortLabel: String {
        switch self {
        case .character: "Character"
        case .subject: "Subject"
        case .outfit: "Outfit"
        case .location: "Location"
        case .item: "Item"
        case .motion: "Motion"
        case .video: "Video"
        case .style: "Style"
        case .audio: "Audio"
        case .reference: "Reference"
        }
    }

    var guidance: String {
        switch self {
        case .character:
            "Use Character for human people: RefPacks prompts assume human facial features, hair and body proportions."
        case .subject:
            "Use Subject for creatures, dragons, animals or stylized designs: avoids human hair and face assumptions."
        case .outfit:
            "Supplies clothing worn by a character or subject without adding a second person."
        case .location:
            "Defines the environment, architecture and background setting across shots."
        case .item:
            "Preserves an object's shape, proportions, colors, materials and distinctive details."
        case .motion:
            "Supplies target poses, movement and temporal structure from video clips."
        case .video:
            "Supplies source video performance and temporal structure."
        case .style:
            "Supplies aesthetic, palette, lighting and rendering style without defining a new subject."
        case .audio:
            "Supplies a standalone voice or audio reference for H3 Ref2VA."
        case .reference:
            "Generic reference pictures, clips or audio without a typed role definition."
        }
    }

    var refModConceptType: String {
        switch self {
        case .character, .subject: "identity"
        case .outfit: "clothing"
        case .location: "background"
        case .motion, .video: "pose_motion"
        case .style: "style"
        case .audio: "voice"
        case .item, .reference: "generic"
        }
    }

    var isSubjectRole: Bool {
        self == .subject || self == .character || self == .item
    }

    var requiredMediaKind: RefPackMediaKind? {
        switch self {
        case .character, .subject, .item, .outfit, .location, .style: .image
        case .motion, .video: .video
        case .audio: .audio
        case .reference: nil
        }
    }

    var presentationRank: Int {
        switch self {
        case .subject, .character, .item: 0
        case .outfit: 1
        case .location: 2
        case .style, .reference: 3
        case .video, .motion: 4
        case .audio: 5
        }
    }
}

enum RefPackVideoFramePolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case padFinalFrame = "pad final frame"
    case trimTail = "trim tail"

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .padFinalFrame: "Pad final frame to 17k+5"
        case .trimTail: "Trim tail to 17k+5"
        }
    }
}

enum RefModBudgetPolicy: String, Codable, CaseIterable, Sendable {
    case error, truncate
}

enum ReferenceAssetSlug {
    static let maxLength = 64

    static func sanitize(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = "", lastWasDash = false
        for scalar in lower.unicodeScalars {
            let allowed = isASCIIAlphanumeric(scalar) || scalar == "." || scalar == "_" || scalar == "-"
            if allowed {
                result.unicodeScalars.append(scalar)
                lastWasDash = scalar == "-"
            } else if !lastWasDash, !result.isEmpty {
                result.append("-")
                lastWasDash = true
            }
        }
        result = trimEdgePunctuation(result)
        if result.hasSuffix(".references") {
            result = trimEdgePunctuation(String(result.dropLast(".references".count)))
        }
        if result.count > maxLength { result = String(result.prefix(maxLength)) }
        return result.isEmpty ? "concept" : result
    }

    static func isValid(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= maxLength, !slug.hasSuffix(".references") else { return false }
        let scalars = Array(slug.unicodeScalars)
        guard let first = scalars.first, isASCIIAlphanumeric(first) else { return false }
        return scalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    private static func trimEdgePunctuation(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (65 ... 90).contains(scalar.value)
            || (97 ... 122).contains(scalar.value)
            || (48 ... 57).contains(scalar.value)
    }
}

enum ReferenceAssetPaths {
    static let rootFolderName = "reference-assets"
    static let audioFolderName = "audio"
    static let bundlesFolderName = "bundles"
    static let referencesSuffix = ".references.safetensors"
    static let supportedAudioExtensions: Set<String> = ["wav", "flac", "mp3", "m4a", "ogg"]

    static func rootFolder(in project: URL) -> URL {
        ProjectAppState.folder(in: project).appendingPathComponent(rootFolderName, isDirectory: true)
    }

    static func audioFolder(in project: URL) -> URL {
        rootFolder(in: project).appendingPathComponent(audioFolderName, isDirectory: true)
    }

    static func bundlesFolder(in project: URL) -> URL {
        rootFolder(in: project).appendingPathComponent(bundlesFolderName, isDirectory: true)
    }

    static func buildFolder(slug: String, buildID: String, in project: URL) -> URL {
        rootFolder(in: project).appendingPathComponent(slug, isDirectory: true)
            .appendingPathComponent(buildID, isDirectory: true)
    }

    static func relativeBuildDirectory(slug: String, buildID: String) -> String {
        "\(ProjectAppState.folderName)/\(rootFolderName)/\(slug)/\(buildID)"
    }

    static func bundleFileURL(sceneSlug: String, in project: URL) -> URL {
        bundlesFolder(in: project).appendingPathComponent(sceneSlug + referencesSuffix)
    }

    static func bundleMapURL(sceneSlug: String, in project: URL) -> URL {
        bundlesFolder(in: project).appendingPathComponent(sceneSlug + ".reference-map.json")
    }
}

struct ConceptReferenceConfig: Equatable, Sendable {
    static let defaultReferenceMegapixels = 0.3
    static let defaultRefModResolution = 1024
    static let defaultRefModMaxTokens = 5120

    var role: RefPackRole
    var referenceDescription = ""
    var selectedMediaNames: [String] = []
    var voiceClipRelativePath: String?
    var includeRefPack = true
    var includeRefMod = true
    var useMasksForRefMod = true
    var backgroundRetention = 0.0
    var referenceMegapixels = defaultReferenceMegapixels
    var refModResolution = defaultRefModResolution
    var refModMaxTokens = defaultRefModMaxTokens
    var videoFramePolicy: RefPackVideoFramePolicy = .padFinalFrame

    static func defaultConfig(for concept: Concept, mediaNames: [String] = []) -> ConceptReferenceConfig {
        let role = RefPackRole.defaultRole(for: concept.targetConcept)
        return ConceptReferenceConfig(
            role: role,
            referenceDescription: concept.traitsToLearn.joined(separator: "; "),
            selectedMediaNames: Array(compatibleMediaNames(mediaNames, for: role).prefix(6))
        )
    }

    static func compatibleMediaNames(_ mediaNames: [String], for role: RefPackRole) -> [String] {
        switch role.requiredMediaKind {
        case .audio: []
        case .image: mediaNames.filter { !Sources.isVideo(Sources.suffix(of: $0)) }
        case .video: mediaNames.filter { Sources.isVideo(Sources.suffix(of: $0)) }
        case nil: mediaNames
        }
    }

    var requestedFormats: [String] {
        var result: [String] = []
        if includeRefPack { result.append("refpack") }
        if includeRefMod { result.append("refmod") }
        return result
    }

    func voiceClipURL(in projectDirectory: URL) -> URL? {
        guard let voiceClipRelativePath, !voiceClipRelativePath.isEmpty else { return nil }
        return ReferenceAssetPaths.confinedURL(relativePath: voiceClipRelativePath, in: projectDirectory)
    }
}

extension ConceptReferenceConfig: Codable {
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        role = try box.decodeIfPresent(RefPackRole.self, forKey: .role) ?? .subject
        referenceDescription = try box.decodeIfPresent(String.self, forKey: .referenceDescription) ?? ""
        selectedMediaNames = try box.decodeIfPresent([String].self, forKey: .selectedMediaNames) ?? []
        voiceClipRelativePath = try box.decodeIfPresent(String.self, forKey: .voiceClipRelativePath)
        includeRefPack = try box.decodeIfPresent(Bool.self, forKey: .includeRefPack) ?? true
        includeRefMod = try box.decodeIfPresent(Bool.self, forKey: .includeRefMod) ?? true
        useMasksForRefMod = try box.decodeIfPresent(Bool.self, forKey: .useMasksForRefMod) ?? true
        backgroundRetention = try box.decodeIfPresent(Double.self, forKey: .backgroundRetention) ?? 0.0
        referenceMegapixels = try box.decodeIfPresent(Double.self, forKey: .referenceMegapixels)
            ?? Self.defaultReferenceMegapixels
        refModResolution = try box.decodeIfPresent(Int.self, forKey: .refModResolution)
            ?? Self.defaultRefModResolution
        refModMaxTokens = try box.decodeIfPresent(Int.self, forKey: .refModMaxTokens) ?? Self.defaultRefModMaxTokens
        videoFramePolicy = try box.decodeIfPresent(RefPackVideoFramePolicy.self, forKey: .videoFramePolicy)
            ?? .padFinalFrame
    }
}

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
    let role: RefPackRole
    let conceptType: String
    var description = ""
    let formats: [String]
    let referenceMegapixels: Double
    let refModResolution: Int
    let refModMaxTokens: Int
    var refModBudgetPolicy: RefModBudgetPolicy = .error
    let refModBackgroundRetention: Double
    let videoFramePolicy: RefPackVideoFramePolicy
    let sources: [ReferenceAssetManifestSource]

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
    let filename: String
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
    let name: String
    var trigger: String?
    let role: RefPackRole
    let conceptType: String
    var description = ""
    var modelFamily = "minimax-h3"
    var vaeSourceRepo = "Comfy-Org/MiniMax-H3"
    var vaeSourceRevision = ""
    var videoVAEFile: String?
    var audioVAEFile: String?
    var referenceMegapixels = ConceptReferenceConfig.defaultReferenceMegapixels
    var refModResolution = ConceptReferenceConfig.defaultRefModResolution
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
        case videoVAEFile = "video_vae_file"
        case audioVAEFile = "audio_vae_file"
        case referenceMegapixels = "reference_megapixels"
        case refModResolution = "refmod_resolution"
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
        videoVAEFile = try box.decodeIfPresent(String.self, forKey: .videoVAEFile)
        audioVAEFile = try box.decodeIfPresent(String.self, forKey: .audioVAEFile)
        referenceMegapixels = try box.decodeIfPresent(Double.self, forKey: .referenceMegapixels)
            ?? ConceptReferenceConfig.defaultReferenceMegapixels
        refModResolution = try box.decodeIfPresent(Int.self, forKey: .refModResolution)
            ?? ConceptReferenceConfig.defaultRefModResolution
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

struct BuiltReferenceAsset: Codable, Equatable, Identifiable, Sendable {
    var id: String {
        buildID
    }

    let buildID: String
    let slug: String
    let trigger: String
    let relativeDirectory: String
    let receipt: ReferenceAssetReceipt
    let createdAt: Date

    var visualRefPackArtifact: ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefPackVisual }
    }

    var audioRefPackArtifact: ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefPackAudio }
    }

    var refModArtifact: ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefMod }
    }

    var totalRefPackTokens: Int {
        receipt.visualTokensRefpack + receipt.audioTokens
    }

    var totalRefModTokens: Int {
        receipt.visualTokensRefmod + receipt.audioTokens
    }

    func directoryURL(in projectDirectory: URL) -> URL? {
        ReferenceAssetPaths.confinedURL(relativePath: relativeDirectory, in: projectDirectory)
    }

    func artifactURL(kind: String, in projectDirectory: URL) -> URL? {
        guard let directory = directoryURL(in: projectDirectory),
              let artifact = receipt.artifacts.first(where: { $0.kind == kind }) else { return nil }
        return ReferenceAssetPaths.confinedURL(relativePath: artifact.path, in: directory)
    }

    func previewURL(in projectDirectory: URL) -> URL? {
        guard let directory = directoryURL(in: projectDirectory) else { return nil }
        return ReferenceAssetPaths.confinedURL(relativePath: receipt.previewPath ?? "preview.png", in: directory)
    }

    func hasAvailableRefPack(in projectDirectory: URL) -> Bool {
        artifactURL(kind: ReferenceAssetArtifact.kindRefPackVisual, in: projectDirectory) != nil
            || artifactURL(kind: ReferenceAssetArtifact.kindRefPackAudio, in: projectDirectory) != nil
    }
}

extension ProjectAppState {
    func referenceConfig(for concept: Concept, mediaNames: [String] = []) -> ConceptReferenceConfig {
        referenceConfigs[concept.trigger]
            ?? ConceptReferenceConfig.defaultConfig(for: concept, mediaNames: mediaNames)
    }

    func latestBuiltReferenceAsset(forTrigger trigger: String) -> BuiltReferenceAsset? {
        builtReferenceAssets
            .filter { $0.trigger == trigger }
            .sorted { $0.createdAt > $1.createdAt }
            .first
    }

    var latestBuiltReferenceAssetsBySlug: [BuiltReferenceAsset] {
        var latest: [String: BuiltReferenceAsset] = [:]
        for asset in builtReferenceAssets {
            if let existing = latest[asset.slug], existing.createdAt >= asset.createdAt { continue }
            latest[asset.slug] = asset
        }
        return latest.values.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.slug < $1.slug
        }
    }
}
