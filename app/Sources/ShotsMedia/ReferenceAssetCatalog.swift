import Foundation
import PrevisCore

/// Roles supported by `ComfyUI-RefPacks` (`core.py:ROLES`).
public enum ReferenceAssetRole: String, Codable, Sendable, CaseIterable {
    case subject, character, item, video, motion, outfit, location, reference, audio, style

    /// Roles sharing the unique `<Subject n>` namespace (`ComfyUI-RefPacks/core.py:SUBJECT_ROLES`).
    public var isSubjectRole: Bool {
        self == .subject || self == .character || self == .item
    }

    public var defaultMediaKind: ReferenceMediaKind {
        switch self {
        case .video, .motion: .video
        case .audio: .audio
        default: .image
        }
    }

    public var displayName: String {
        switch self {
        case .subject: "Subject"
        case .character: "Character"
        case .item: "Item"
        case .video: "Video"
        case .motion: "Motion"
        case .outfit: "Outfit"
        case .location: "Location"
        case .reference: "Reference"
        case .audio: "Audio"
        case .style: "Style"
        }
    }

    /// Presentation ordering bucket matching `ComfyUI-MiniMax-H3-RefPacks/core.py:assemble`.
    var presentationBucket: Int {
        switch self {
        case .subject, .character, .item: 0
        case .outfit: 1
        case .location: 2
        case .style, .reference: 3
        case .video, .motion: 4
        case .audio: 5
        }
    }

    func aliasTag(roleID: Int) -> String? {
        switch self {
        case .subject: "<Subject \(roleID)>"
        case .character: "<Character \(roleID)>"
        case .item: "<Item \(roleID)>"
        case .outfit: "<Outfit \(roleID)>"
        case .location: "<Location \(roleID)>"
        case .style: "<Style \(roleID)>"
        case .motion: "<Motion \(roleID)>"
        case .video, .audio, .reference: nil
        }
    }
}

/// Media entry kind inside a RefPack container (`ComfyUI-RefPacks/core.py`).
public enum ReferenceMediaKind: String, Codable, Sendable, CaseIterable {
    case image, video, audio

    public var tagPrefix: String {
        switch self {
        case .image: "Picture"
        case .video: "Video"
        case .audio: "Audio"
        }
    }
}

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
        createdAt: String? = nil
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
    }
}

/// One resolved built reference asset located on disk in `.conceptstudio/reference-assets/`.
public struct ReferenceAssetRecord: Sendable, Equatable, Identifiable {
    public var id: String {
        receipt.slug
    }

    public var receipt: ReferenceAssetReceipt
    public var buildDirectory: URL

    public var slug: String {
        receipt.slug
    }

    public var name: String {
        receipt.name
    }

    public var role: ReferenceAssetRole {
        receipt.role
    }

    public var description: String {
        receipt.description
    }

    public var visualTokensRefPack: Int {
        artifactURL(for: .refpackVisual) != nil ? receipt.visualTokensRefPack : 0
    }

    public var visualTokensRefMod: Int {
        artifactURL(for: .refmod) != nil ? receipt.visualTokensRefMod : 0
    }

    public var audioTokens: Int {
        hasRefPackAudio || refModIncludesAudio ? receipt.audioTokens : 0
    }

    public var hasRefPackAudio: Bool {
        artifactURL(for: .refpackAudio) != nil
    }

    public var hasRefMod: Bool {
        artifactURL(for: .refmod) != nil
    }

    public var refModIncludesAudio: Bool {
        guard let refmod = artifact(for: .refmod), artifactURL(for: .refmod) != nil else { return false }
        return refmod.entryKinds.contains(.audio) || (receipt.role == .audio && receipt.audioTokens > 0)
    }

    public var totalTokensRefPack: Int {
        let refpackAudio = hasRefPackAudio ? (artifact(for: .refpackAudio)?.tokens ?? 0) : 0
        let effectiveAudio = hasRefPackAudio ? (refpackAudio > 0 ? refpackAudio : receipt.audioTokens) : 0
        return visualTokensRefPack + effectiveAudio
    }

    public var totalTokensRefMod: Int {
        guard let refmod = artifact(for: .refmod), artifactURL(for: .refmod) != nil else { return 0 }
        // The artifact's own count is exact; `receipt.audioTokens` is the larger RefPack count
        // when RefMod audio was capped at 30 s. Older receipts without it fall back to the sum.
        if refmod.tokens > 0 { return refmod.tokens }
        return receipt.visualTokensRefMod + (refModIncludesAudio ? receipt.audioTokens : 0)
    }

    public init(receipt: ReferenceAssetReceipt, buildDirectory: URL) {
        self.receipt = receipt
        self.buildDirectory = buildDirectory
    }

    public func artifact(for kind: ReferenceAssetArtifact.Kind) -> ReferenceAssetArtifact? {
        receipt.artifacts.first { $0.kind == kind }
    }

    public func artifactURL(for kind: ReferenceAssetArtifact.Kind) -> URL? {
        guard let artifact = artifact(for: kind),
              let url = ReferenceAssetCatalog.safeRelativeURL(artifact.path, base: buildDirectory),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { return nil }
        return url
    }
}

/// Summary of an assembled `.references.safetensors` bundle found in the reference-assets folder.
public struct ReferenceBundleRecord: Sendable, Equatable, Identifiable {
    public struct Group: Sendable, Equatable {
        public var name: String
        public var role: ReferenceAssetRole
        public var roleID: Int
        public var subjectID: Int?
        public var entryKinds: [ReferenceMediaKind]
    }

    public var id: String {
        slug
    }

    public var slug: String
    public var url: URL
    public var target: String?
    public var groups: [Group]

    public init(slug: String, url: URL, target: String? = nil, groups: [Group] = []) {
        self.slug = slug
        self.url = url
        self.target = target
        self.groups = groups
    }
}

/// Scans `.conceptstudio/reference-assets/` receipts and `.references.safetensors` bundles.
public enum ReferenceAssetCatalog {
    public static let refModTokenLimit = 5120
    public static let h3AttentionTokenCeiling = 8192

    public static func folder(inProject project: URL) -> URL {
        project
            .appendingPathComponent(".conceptstudio", isDirectory: true)
            .appendingPathComponent("reference-assets", isDirectory: true)
    }

    /// Scans `folder` for the latest valid `receipt.json` per `<slug>`, sorted by display name then slug.
    public static func scan(in folder: URL) -> [ReferenceAssetRecord] {
        let canonicalRoot = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let topEntries = try? FileManager.default.contentsOfDirectory(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var candidates: [String: [(record: ReferenceAssetRecord, sortKey: String, modified: Date)]] = [:]
        for entry in topEntries where isConfinedDirectory(entry, within: canonicalRoot) {
            let folderName = entry.lastPathComponent
            if folderName == "audio" || folderName == "bundles" { continue }
            for buildDir in receiptDirectories(under: entry, within: canonicalRoot) {
                if let loaded = loadReceiptRecord(in: buildDir, within: canonicalRoot) {
                    candidates[loaded.record.slug, default: []].append(loaded)
                }
            }
        }
        return candidates.values.compactMap { list in
            list.max { lhs, rhs in
                lhs.sortKey != rhs.sortKey ? lhs.sortKey < rhs.sortKey : lhs.modified < rhs.modified
            }?.record
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.slug < rhs.slug : order == .orderedAscending
        }
    }

    /// Scans `folder` (and `folder/bundles/`) for `.references.safetensors` bundles with valid metadata.
    public static func scanBundles(in folder: URL) -> [ReferenceBundleRecord] {
        let canonicalRoot = folder.resolvingSymlinksInPath().standardizedFileURL
        var directories = [canonicalRoot]
        let bundlesDir = canonicalRoot.appendingPathComponent("bundles", isDirectory: true)
        if isConfinedDirectory(bundlesDir, within: canonicalRoot) {
            directories.append(bundlesDir)
        }
        var records: [ReferenceBundleRecord] = []
        var seen: Set<String> = []
        for directory in directories {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.lastPathComponent.hasSuffix(".references.safetensors") {
                guard isConfinedFile(file, within: canonicalRoot) else { continue }
                if let bundle = parseBundle(at: file), seen.insert(bundle.slug).inserted {
                    records.append(bundle)
                }
            }
        }
        return records.sorted { $0.slug < $1.slug }
    }

    static func safeFileSlug(_ slug: String) -> String {
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"
        )
        let cleaned = String(String.UnicodeScalarView(slug.unicodeScalars.filter { allowed.contains($0) }))
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." || cleaned.hasPrefix(".") {
            return PackageNames.slug(slug)
        }
        return cleaned
    }

    /// Resolves `relativePath` inside `base`, rejecting traversal segments and symlinks escaping `base`.
    static func safeRelativeURL(_ relativePath: String, base: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"), !relativePath.contains("\0")
        else { return nil }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(".."), !parts.contains(""), !parts.contains(".") else { return nil }
        let manager = FileManager.default
        let canonicalRoot = base.resolvingSymlinksInPath().standardizedFileURL
        var current = canonicalRoot
        for part in parts {
            current.appendPathComponent(String(part))
            if (try? manager.destinationOfSymbolicLink(atPath: current.path)) != nil {
                return nil
            }
        }
        let resolved = current.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else { return nil }
        return resolved
    }

    static func normalizedSlug(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func isConfinedDirectory(_ url: URL, within canonicalRoot: URL) -> Bool {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { return false }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else { return false }
        return (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private static func isConfinedFile(_ url: URL, within canonicalRoot: URL) -> Bool {
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { return false }
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(canonicalRoot.path + "/") else { return false }
        return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func receiptDirectories(under slugFolder: URL, within canonicalRoot: URL) -> [URL] {
        var dirs: [URL] = []
        if isConfinedFile(slugFolder.appendingPathComponent("receipt.json"), within: canonicalRoot) {
            dirs.append(slugFolder)
        }
        if let children = try? FileManager.default.contentsOfDirectory(
            at: slugFolder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) {
            for child in children where isConfinedDirectory(child, within: canonicalRoot) {
                if isConfinedFile(child.appendingPathComponent("receipt.json"), within: canonicalRoot) {
                    dirs.append(child)
                }
            }
        }
        return dirs
    }

    private static func loadReceiptRecord(
        in buildDir: URL,
        within canonicalRoot: URL
    ) -> (record: ReferenceAssetRecord, sortKey: String, modified: Date)? {
        let receiptURL = buildDir.appendingPathComponent("receipt.json")
        guard isConfinedFile(receiptURL, within: canonicalRoot),
              let data = try? Data(contentsOf: receiptURL),
              let receipt = try? JSONDecoder().decode(ReferenceAssetReceipt.self, from: data),
              receipt.schemaVersion == ReferenceAssetReceipt.supportedSchemaVersion,
              !receipt.slug.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        let canonicalBuild = buildDir.resolvingSymlinksInPath().standardizedFileURL
        let record = ReferenceAssetRecord(receipt: receipt, buildDirectory: canonicalBuild)
        let hasValidArtifact = receipt.artifacts.contains { artifact in
            guard let url = safeRelativeURL(artifact.path, base: canonicalBuild) else { return false }
            return isConfinedFile(url, within: canonicalRoot)
        }
        guard hasValidArtifact else { return nil }
        let modified = (try? receiptURL.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate) ?? .distantPast
        return (record, "\(receipt.createdAt ?? "")|\(canonicalBuild.lastPathComponent)", modified)
    }

    private static func parseBundle(at url: URL) -> ReferenceBundleRecord? {
        guard let header = try? SafetensorsHeader.read(at: url),
              let rawMeta = header.metadata["bexplains_references"],
              let metaData = rawMeta.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
              json["format"] as? String == "bexplains.references",
              let refs = json["references"] as? [String: Any],
              let rawGroups = refs["groups"] as? [[String: Any]]
        else { return nil }
        let defaultSlug = String(url.lastPathComponent.dropLast(".references.safetensors".count))
        let slug = (json["name"] as? String).flatMap(normalizedSlug) ?? defaultSlug
        let groups: [ReferenceBundleRecord.Group] = rawGroups.compactMap { dict in
            guard let name = dict["name"] as? String,
                  let roleRaw = dict["role"] as? String,
                  let role = ReferenceAssetRole(rawValue: roleRaw),
                  let roleID = dict["role_id"] as? Int
            else { return nil }
            let entries = dict["entries"] as? [[String: Any]] ?? []
            let kinds = entries.compactMap { ($0["kind"] as? String).flatMap(ReferenceMediaKind.init(rawValue:)) }
            return ReferenceBundleRecord.Group(
                name: name, role: role, roleID: roleID, subjectID: dict["subject_id"] as? Int, entryKinds: kinds
            )
        }
        return ReferenceBundleRecord(slug: slug, url: url, target: refs["target"] as? String, groups: groups)
    }
}
