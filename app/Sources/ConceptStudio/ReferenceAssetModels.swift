import ConceptCore
import Foundation
import ShotsMedia

typealias RefPackRole = ReferenceAssetRole
typealias RefPackMediaKind = ReferenceMediaKind

extension ReferenceAssetRole {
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

    var requiredMediaKind: RefPackMediaKind? {
        self == .reference ? nil : defaultMediaKind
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
        result = String(trimEdgePunctuation(result).prefix(maxLength))
        while result.hasSuffix(".references") {
            result = trimEdgePunctuation(String(result.dropLast(".references".count)))
        }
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

typealias ReferenceAssetPaths = ShotsMedia.ReferenceAssetPaths

extension ReferenceAssetPaths {
    static let supportedAudioExtensions: Set<String> = ["wav", "flac", "mp3", "m4a", "ogg"]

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
    static let defaultReferenceMegapixels = H3ReferenceBudget.shared.referenceMegapixels
    static let defaultRefModResolution = H3ReferenceBudget.shared.refmodResolution
    static let defaultRefModMaxTokens = H3ReferenceBudget.shared.refmodMaxTokens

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

    var audioRefPackArtifact: ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefPackAudio }
    }

    private var tokens: BuiltReferenceTokens {
        let visual = receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefPackVisual }
        let mod = receipt.artifacts.first { $0.kind == ReferenceAssetArtifact.kindRefMod }
        return BuiltReferenceTokens(
            packVisual: visual?.tokens, packAudio: audioRefPackArtifact?.tokens, mod: mod?.tokens,
            modIncludesAudio: mod?.entryKinds.contains(.audio) == true || receipt.role == .audio,
            legacyPackVisual: receipt.visualTokensRefpack, legacyModVisual: receipt.visualTokensRefmod,
            legacyAudio: receipt.audioTokens
        )
    }

    var totalRefPackTokens: Int {
        receipt.artifacts.isEmpty ? receipt.visualTokensRefpack + receipt.audioTokens : tokens.refPack
    }

    var totalRefModTokens: Int {
        receipt.artifacts.isEmpty ? receipt.visualTokensRefmod + receipt.audioTokens : tokens.refMod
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
