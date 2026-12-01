import Foundation
import PrevisCore

/// Deterministic post-merge deduplicated reference map for one shot (`references/reference-map.json`).
public struct ShotReferenceMap: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public struct Group: Codable, Sendable, Equatable, Identifiable {
        public var id: String {
            "\(slug):\(role.rawValue):\(roleID)"
        }

        public var slug: String
        public var name: String
        public var role: ReferenceAssetRole
        public var roleID: Int
        public var subjectID: Int?
        public var subjectTag: String?
        public var roleAlias: String?
        public var tags: [String]
        public var mediaKinds: [ReferenceMediaKind]
        public var description: String
        public var entityIDs: [EntityID]
        public var packagePath: String?

        public init(
            slug: String,
            name: String,
            role: ReferenceAssetRole,
            roleID: Int,
            subjectID: Int? = nil,
            subjectTag: String? = nil,
            roleAlias: String? = nil,
            tags: [String] = [],
            mediaKinds: [ReferenceMediaKind] = [],
            description: String = "",
            entityIDs: [EntityID] = [],
            packagePath: String? = nil
        ) {
            self.slug = slug
            self.name = name
            self.role = role
            self.roleID = roleID
            self.subjectID = subjectID
            self.subjectTag = subjectTag
            self.roleAlias = roleAlias
            self.tags = tags
            self.mediaKinds = mediaKinds
            self.description = description
            self.entityIDs = entityIDs
            self.packagePath = packagePath
        }
    }

    public struct AssetSummary: Codable, Sendable, Equatable, Identifiable {
        public var id: String {
            slug
        }

        public var slug: String
        public var name: String
        public var role: ReferenceAssetRole
        public var description: String
        public var entityIDs: [EntityID]
        public var refpackVisualPath: String?
        public var refpackAudioPath: String?
        public var refmodPath: String?
        public var visualTokensRefPack: Int
        public var visualTokensRefMod: Int
        public var audioTokens: Int

        public init(
            slug: String,
            name: String,
            role: ReferenceAssetRole,
            description: String = "",
            entityIDs: [EntityID] = [],
            refpackVisualPath: String? = nil,
            refpackAudioPath: String? = nil,
            refmodPath: String? = nil,
            visualTokensRefPack: Int = 0,
            visualTokensRefMod: Int = 0,
            audioTokens: Int = 0
        ) {
            self.slug = slug
            self.name = name
            self.role = role
            self.description = description
            self.entityIDs = entityIDs
            self.refpackVisualPath = refpackVisualPath
            self.refpackAudioPath = refpackAudioPath
            self.refmodPath = refmodPath
            self.visualTokensRefPack = visualTokensRefPack
            self.visualTokensRefMod = visualTokensRefMod
            self.audioTokens = audioTokens
        }
    }

    public var schemaVersion: Int
    public var groups: [Group]
    public var assets: [AssetSummary]
    public var missingSlugs: [String]
    public var visualTokensRefPack: Int
    public var visualTokensRefMod: Int
    public var audioTokens: Int
    public var totalTokensRefPack: Int
    public var totalTokensRefMod: Int
    public var pictureCount: Int
    public var videoCount: Int
    public var audioCount: Int
    public var allowRawPromptRequired: Bool

    public var isEmpty: Bool {
        groups.isEmpty && assets.isEmpty
    }

    public var hasAudioReference: Bool {
        audioCount > 0
    }

    /// Groups sorted in `ComfyUI-MiniMax-H3-RefPacks/core.py:assemble` definition order.
    public var orderedForPrompt: [Group] {
        groups.enumerated().sorted { lhs, rhs in
            let lKey = (lhs.element.role.presentationBucket, lhs.element.subjectID ?? lhs.element.roleID, lhs.offset)
            let rKey = (rhs.element.role.presentationBucket, rhs.element.subjectID ?? rhs.element.roleID, rhs.offset)
            return lKey < rKey
        }.map(\.element)
    }

    public var validSubjectTags: Set<String> {
        Set(groups.compactMap(\.subjectTag))
    }

    public var validPictureTags: Set<String> {
        pictureCount > 0 ? Set((1 ... pictureCount).map { "<Picture \($0)>" }) : []
    }

    public var validVideoTags: Set<String> {
        videoCount > 0 ? Set((1 ... videoCount).map { "<Video \($0)>" }) : []
    }

    public var validAudioTags: Set<String> {
        audioCount > 0 ? Set((1 ... audioCount).map { "<Audio \($0)>" }) : []
    }

    public var allValidNativeTags: Set<String> {
        validSubjectTags.union(validPictureTags).union(validVideoTags).union(validAudioTags)
    }

    public init(
        schemaVersion: Int = ShotReferenceMap.schemaVersion,
        groups: [Group] = [],
        assets: [AssetSummary] = [],
        missingSlugs: [String] = [],
        visualTokensRefPack: Int = 0,
        visualTokensRefMod: Int = 0,
        audioTokens: Int = 0,
        totalTokensRefPack: Int? = nil,
        totalTokensRefMod: Int? = nil,
        pictureCount: Int = 0,
        videoCount: Int = 0,
        audioCount: Int = 0,
        allowRawPromptRequired: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.groups = groups
        self.assets = assets
        self.missingSlugs = missingSlugs
        self.visualTokensRefPack = visualTokensRefPack
        self.visualTokensRefMod = visualTokensRefMod
        self.audioTokens = audioTokens
        self.totalTokensRefPack = totalTokensRefPack ?? (visualTokensRefPack + audioTokens)
        self.totalTokensRefMod = totalTokensRefMod ?? (visualTokensRefMod + audioTokens)
        self.pictureCount = pictureCount
        self.videoCount = videoCount
        self.audioCount = audioCount
        self.allowRawPromptRequired = allowRawPromptRequired
    }
}

public extension ReferenceAssetCatalog {
    static func resolve(scene: PrevisScene, shot: Shot, in folder: URL) -> ShotReferenceMap {
        resolve(scene: scene, shot: shot, catalog: scan(in: folder))
    }

    static func resolve(scene: PrevisScene, shot: Shot, catalog: [ReferenceAssetRecord]) -> ShotReferenceMap {
        var bindings: [(slug: String, entityID: EntityID?)] = []
        for entity in scene.entities {
            if let slug = normalizedSlug(entity.referenceAssetSlug) {
                bindings.append((slug: slug, entityID: entity.id))
            }
        }
        for rawSlug in shot.referenceAssetSlugs {
            if let slug = normalizedSlug(rawSlug) {
                bindings.append((slug: slug, entityID: nil))
            }
        }
        return buildMap(bindings: bindings, catalog: catalog)
    }

    /// Deduplicates slugs preserving first-seen order, gates artifacts on confined on-disk presence,
    /// assigns RefPacks `role_id` + shared `subject_id`, and numbers native tags in `image → video → audio` order.
    static func buildMap(
        bindings: [(slug: String, entityID: EntityID?)],
        catalog: [ReferenceAssetRecord]
    ) -> ShotReferenceMap {
        let bySlug = Dictionary(uniqueKeysWithValues: catalog.map { ($0.slug, $0) })
        var orderedSlugs: [String] = []
        var entitiesBySlug: [String: [EntityID]] = [:]
        for binding in bindings {
            guard let slug = normalizedSlug(binding.slug) else { continue }
            if entitiesBySlug[slug] == nil {
                orderedSlugs.append(slug)
                entitiesBySlug[slug] = []
            }
            if let entityID = binding.entityID, !(entitiesBySlug[slug]?.contains(entityID) ?? false) {
                entitiesBySlug[slug, default: []].append(entityID)
            }
        }

        var missingSlugs: [String] = []
        var rawGroups: [RawReferenceGroup] = []
        var summaries: [ShotReferenceMap.AssetSummary] = []
        var usedPaths: Set<String> = []
        var visualRefPack = 0
        var visualRefMod = 0
        var audioTokens = 0
        var totalRefPack = 0
        var totalRefMod = 0

        for slug in orderedSlugs {
            guard let record = bySlug[slug] else {
                missingSlugs.append(slug)
                continue
            }
            let visualArtifact = record.artifactURL(for: .refpackVisual) != nil ? record
                .artifact(for: .refpackVisual) : nil
            let audioArtifact = record.artifactURL(for: .refpackAudio) != nil ? record
                .artifact(for: .refpackAudio) : nil
            let refmodArtifact = record.artifactURL(for: .refmod) != nil ? record.artifact(for: .refmod) : nil
            guard visualArtifact != nil || audioArtifact != nil || refmodArtifact != nil else {
                missingSlugs.append(slug)
                continue
            }

            let entityIDs = entitiesBySlug[slug] ?? []
            let safeSlug = safeFileSlug(record.slug)
            let visualPath = visualArtifact != nil
                ? claimPackagePath(directory: "references/refpack", stem: safeSlug, used: &usedPaths) : nil
            let audioPath = audioArtifact != nil
                ? claimPackagePath(directory: "references/refpack", stem: "\(safeSlug).audio", used: &usedPaths) : nil
            let refmodPath = refmodArtifact != nil
                ? claimPackagePath(directory: "references/refmod", stem: safeSlug, used: &usedPaths) : nil

            if let visualArtifact {
                rawGroups.append(RawReferenceGroup(
                    record: record, role: record.role,
                    mediaKinds: entryKinds(for: visualArtifact, defaultKind: record.role.defaultMediaKind),
                    entityIDs: entityIDs, packagePath: visualPath
                ))
            }
            if let audioArtifact {
                rawGroups.append(RawReferenceGroup(
                    record: record, role: .audio,
                    mediaKinds: entryKinds(for: audioArtifact, defaultKind: .audio),
                    entityIDs: entityIDs, packagePath: audioPath
                ))
            }
            summaries.append(ShotReferenceMap.AssetSummary(
                slug: record.slug, name: record.name, role: record.role, description: record.description,
                entityIDs: entityIDs, refpackVisualPath: visualPath, refpackAudioPath: audioPath,
                refmodPath: refmodPath, visualTokensRefPack: record.visualTokensRefPack,
                visualTokensRefMod: record.visualTokensRefMod, audioTokens: record.audioTokens
            ))
            visualRefPack += record.visualTokensRefPack
            visualRefMod += record.visualTokensRefMod
            audioTokens += record.audioTokens
            totalRefPack += record.totalTokensRefPack
            totalRefMod += record.totalTokensRefMod
        }

        let numbered = assignIDsAndPresentationTags(rawGroups)
        return ShotReferenceMap(
            groups: numbered.groups, assets: summaries, missingSlugs: missingSlugs,
            visualTokensRefPack: visualRefPack, visualTokensRefMod: visualRefMod, audioTokens: audioTokens,
            totalTokensRefPack: totalRefPack, totalTokensRefMod: totalRefMod,
            pictureCount: numbered.pictureCount, videoCount: numbered.videoCount, audioCount: numbered.audioCount,
            allowRawPromptRequired: !numbered.groups.isEmpty
        )
    }
}

private func claimPackagePath(directory: String, stem: String, used: inout Set<String>) -> String {
    var candidate = "\(directory)/\(stem).safetensors"
    var suffix = 2
    while !used.insert(candidate).inserted {
        candidate = "\(directory)/\(stem)-\(suffix).safetensors"
        suffix += 1
    }
    return candidate
}

private struct RawReferenceGroup {
    let record: ReferenceAssetRecord
    let role: ReferenceAssetRole
    let mediaKinds: [ReferenceMediaKind]
    let entityIDs: [EntityID]
    let packagePath: String?
}

private struct NumberedReferenceGroups {
    let groups: [ShotReferenceMap.Group]
    let pictureCount: Int
    let videoCount: Int
    let audioCount: Int
}

private func entryKinds(
    for artifact: ReferenceAssetArtifact,
    defaultKind: ReferenceMediaKind
) -> [ReferenceMediaKind] {
    if !artifact.entryKinds.isEmpty { return artifact.entryKinds }
    return Array(repeating: defaultKind, count: max(1, artifact.entryCount))
}

private func assignIDsAndPresentationTags(_ rawGroups: [RawReferenceGroup]) -> NumberedReferenceGroups {
    var usedSubjects: Set<Int> = []
    var usedRoleIDs: [ReferenceAssetRole: Set<Int>] = [:]
    var assignedIDs: [(roleID: Int, subjectID: Int?)] = []

    func nextFree(in used: Set<Int>) -> Int {
        var candidate = 1
        while used.contains(candidate) {
            candidate += 1
        }
        return candidate
    }

    // Exact `ComfyUI-RefPacks/core.py:add_pack` numbering rules.
    for raw in rawGroups {
        let used = raw.role == .subject ? usedSubjects : (usedRoleIDs[raw.role] ?? [])
        let roleID = nextFree(in: used)
        let subjectID: Int?
        if raw.role.isSubjectRole {
            let sid = raw.role == .subject ? roleID : nextFree(in: usedSubjects)
            subjectID = sid
            usedSubjects.insert(sid)
        } else {
            subjectID = nil
        }
        usedRoleIDs[raw.role, default: []].insert(roleID)
        assignedIDs.append((roleID: roleID, subjectID: subjectID))
    }

    // Exact `ComfyUI-MiniMax-H3-RefPacks/core.py:reference_layout` presentation order.
    var groupTags = rawGroups.map { Array(repeating: "", count: $0.mediaKinds.count) }
    var counters: [ReferenceMediaKind: Int] = [.image: 0, .video: 0, .audio: 0]
    for kind in [ReferenceMediaKind.image, .video, .audio] {
        for (groupIndex, raw) in rawGroups.enumerated() {
            for (entryIndex, entryKind) in raw.mediaKinds.enumerated() where entryKind == kind {
                let next = (counters[kind] ?? 0) + 1
                counters[kind] = next
                groupTags[groupIndex][entryIndex] = "<\(kind.tagPrefix) \(next)>"
            }
        }
    }

    let groups = zip(rawGroups.indices, rawGroups).map { index, raw in
        let ids = assignedIDs[index]
        return ShotReferenceMap.Group(
            slug: raw.record.slug,
            name: raw.record.name,
            role: raw.role,
            roleID: ids.roleID,
            subjectID: ids.subjectID,
            subjectTag: ids.subjectID.map { "<Subject \($0)>" },
            roleAlias: raw.role.aliasTag(roleID: ids.roleID),
            tags: groupTags[index],
            mediaKinds: raw.mediaKinds,
            description: raw.record.description,
            entityIDs: raw.entityIDs,
            packagePath: raw.packagePath
        )
    }
    return NumberedReferenceGroups(
        groups: groups,
        pictureCount: counters[.image] ?? 0,
        videoCount: counters[.video] ?? 0,
        audioCount: counters[.audio] ?? 0
    )
}

/// Copies deduplicated `.safetensors` files into a staged package's `references/` folder and writes
/// `references/reference-map.json`.
enum ReferencePackageWriter {
    static func write(
        map: ShotReferenceMap,
        records: [String: ReferenceAssetRecord],
        into folder: URL
    ) throws -> (files: [PackageFile], manifestRefs: [ReferenceAssetRef]) {
        var files: [PackageFile] = []
        var manifestRefs: [ReferenceAssetRef] = []
        let manager = FileManager.default

        func copyArtifact(_ source: URL, to relativePath: String, role: PackageFile.Role) throws {
            guard let destination = ReferenceAssetCatalog.safeRelativeURL(relativePath, base: folder) else {
                throw ShotsMediaError("Refusing to write reference file outside package: \(relativePath).")
            }
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.copyItem(at: source, to: destination)
            files.append(PackageFile(role: role, path: relativePath))
        }

        for summary in map.assets {
            guard let record = records[summary.slug] else {
                throw ShotsMediaError("Reference asset \"\(summary.slug)\" is no longer available on disk.")
            }
            var copiedVisual: String?
            var copiedAudio: String?
            var copiedRefMod: String?

            if let path = summary.refpackVisualPath {
                guard let source = record.artifactURL(for: .refpackVisual) else {
                    throw ShotsMediaError("Reference asset \"\(summary.slug)\" is missing its RefPack file.")
                }
                try copyArtifact(source, to: path, role: .refpack)
                copiedVisual = path
            }
            if let path = summary.refpackAudioPath {
                guard let source = record.artifactURL(for: .refpackAudio) else {
                    throw ShotsMediaError("Reference asset \"\(summary.slug)\" is missing its audio RefPack file.")
                }
                try copyArtifact(source, to: path, role: .refpack)
                copiedAudio = path
            }
            if let path = summary.refmodPath {
                guard let source = record.artifactURL(for: .refmod) else {
                    throw ShotsMediaError("Reference asset \"\(summary.slug)\" is missing its RefMod file.")
                }
                try copyArtifact(source, to: path, role: .refmod)
                copiedRefMod = path
            }
            let slugGroups = map.groups.filter { $0.slug == summary.slug }
            let primaryGroup = slugGroups.first { $0.role == summary.role } ?? slugGroups.first
            manifestRefs.append(ReferenceAssetRef(
                slug: summary.slug,
                name: summary.name,
                role: summary.role,
                roleID: primaryGroup?.roleID,
                subjectID: primaryGroup?.subjectID,
                tags: slugGroups.flatMap(\.tags),
                description: summary.description,
                entityIDs: summary.entityIDs,
                refpackFile: copiedVisual,
                refpackAudioFile: copiedAudio,
                refmodFile: copiedRefMod,
                visualTokensRefPack: summary.visualTokensRefPack,
                visualTokensRefMod: summary.visualTokensRefMod,
                audioTokens: summary.audioTokens
            ))
        }

        let mapPath = "references/reference-map.json"
        let mapURL = folder.appendingPathComponent(mapPath)
        try manager.createDirectory(at: mapURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(map).write(to: mapURL, options: .atomic)
        files.append(PackageFile(role: .refmap, path: mapPath))
        return (files, manifestRefs)
    }
}
