import ConceptCore
import CryptoKit
import Foundation
import ShotsMedia

/// The renderer copies tensor bytes. Only the Mac assigns tags, text, order and the exact header.
struct SceneBundleLayout: Codable, Sendable, Equatable {
    struct Part: Codable, Sendable, Equatable {
        let digest: String
        let key: String
    }

    let header: Data
    let parts: [String: Part]
}

struct SceneBundleEntryInput: Equatable, Sendable {
    let fileURL: URL
    let role: RefPackRole
    var sourceFile: String?
    var slug: String?
    var description = ""
    var contentDigest: String?
}

struct SceneReferenceGroupMap: Codable, Equatable, Sendable, Identifiable {
    var id: String {
        "\(role.rawValue)-\(roleID)"
    }

    let role: RefPackRole
    let roleID: Int
    let subjectID: Int?
    let name: String
    let slug: String?
    let description: String
    let sourceFile: String?
    let primaryTag: String
    let roleAlias: String?
    let mediaTags: [String]
    let entryKinds: [RefPackMediaKind]
    let tokens: Int
    /// One per clip, in tag order. Nil when the group has none.
    var clips: [Clip]?

    struct Clip: Codable, Equatable, Sendable {
        let tag: String
        /// At 24 fps: the clip itself, and what the pack holds after it was fitted to H3's frame grid.
        let sourceFrames: Int?
        let frames: Int?
    }

    enum CodingKeys: String, CodingKey {
        case role, name, slug, description, tokens, clips
        case roleID = "role_id"
        case subjectID = "subject_id"
        case sourceFile = "source_file"
        case primaryTag = "primary_tag"
        case roleAlias = "role_alias"
        case mediaTags = "media_tags"
        case entryKinds = "entry_kinds"
    }
}

struct SceneReferenceMap: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let bundleName: String
    let target: String
    let deduplicatedCount: Int
    let groups: [SceneReferenceGroupMap]
    let visualTokens: Int
    let audioTokens: Int
    let hasAudioRef: Bool
    let allowRawPromptWarning: String?
    let reportLines: [String]
    /// Header preview only. The saved scene map keeps its original schema and latent counts.
    var imageVisionRows: Int?

    enum CodingKeys: String, CodingKey {
        case target, groups
        case schemaVersion = "schema_version"
        case bundleName = "bundle_name"
        case deduplicatedCount = "deduplicated_count"
        case visualTokens = "visual_tokens"
        case audioTokens = "audio_tokens"
        case hasAudioRef = "has_audio_ref"
        case allowRawPromptWarning = "allow_raw_prompt_warning"
        case reportLines = "report_lines"
    }

    var totalTokens: Int {
        visualTokens + audioTokens
    }

    var copyableTagSummary: String {
        var lines = reportLines
        let described = groups.filter { !$0.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !described.isEmpty {
            lines.append("")
            lines.append("Descriptions:")
            for group in described {
                lines.append("\(group.primaryTag) (\(group.name)): \(group.description)")
            }
        }
        lines.append("")
        lines.append("Total tokens: \(totalTokens) (\(visualTokens) visual, \(audioTokens) audio)")
        if let allowRawPromptWarning { lines.append("Note: \(allowRawPromptWarning)") }
        return lines.joined(separator: "\n")
    }
}

enum ReferenceAssetSafetensors {
    static let refPackMetaKey = "bexplains_refpack"
    static let refPackFormat = "bexplains.refpack"
    static let refPackVersion = 1
    static let referencesMetaKey = "bexplains_references"
    static let referencesFormat = "bexplains.references"
    static let referencesVersion = 1
    static let tensorFields = ["latent", "vision", "audio_latent"]

    static let allowRawPromptWarningText =
        "No audio reference is included. Enable Allow Raw Prompt in ComfyUI RefPacks / H3Forge whenever your shot "
            + "contains dialogue or music, or RefPacks will inject 'No dialogue.' and 'No music is requested.'"

    static func bundleInputs(
        for assets: [ReferenceAssetRecord],
        descriptions: [String: String] = [:]
    ) -> [SceneBundleEntryInput] {
        var result: [SceneBundleEntryInput] = []
        for asset in assets {
            let description = (descriptions[asset.slug] ?? asset.receipt.description)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let visualURL = asset.artifactURL(for: .refpackVisual) {
                let digest = asset.artifact(for: .refpackVisual)?.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(SceneBundleEntryInput(
                    fileURL: visualURL, role: asset.receipt.role,
                    sourceFile: "\(asset.slug).safetensors", slug: asset.slug, description: description,
                    contentDigest: digest?.isEmpty == false ? digest?.lowercased() : nil
                ))
            }
            if let audioURL = asset.artifactURL(for: .refpackAudio) {
                let digest = asset.artifact(for: .refpackAudio)?.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(SceneBundleEntryInput(
                    fileURL: audioURL,
                    role: .audio,
                    sourceFile: "\(asset.slug)-audio.safetensors",
                    slug: asset.slug,
                    description: description,
                    contentDigest: digest?.isEmpty == false ? digest?.lowercased() : nil
                ))
            }
        }
        return result
    }

    @discardableResult
    static func assembleSceneBundle(
        entries: [SceneBundleEntryInput], outputURL: URL, bundleName: String? = nil, writeMapURL: URL? = nil
    ) throws -> SceneReferenceMap {
        let resolvedName = bundleName ?? defaultBundleName(for: outputURL)
        let assembled = try freezeBundle(entries: entries, bundleName: resolvedName, outputURL: outputURL)
        if let writeMapURL {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try AtomicFile.write(encoder.encode(assembled.map), to: writeMapURL)
        }
        return assembled.map
    }

    static func freezeBundle(
        entries: [SceneBundleEntryInput], bundleName: String, outputURL: URL
    ) throws -> (map: SceneReferenceMap, layout: SceneBundleLayout) {
        let bundle = try buildBundle(entries: entries, bundleName: bundleName)
        let data = try bundle.file.serialized()
        try AtomicFile.write(data, to: outputURL)
        let payloadBytes = bundle.file.tensors.values.reduce(0) { $0 + $1.data.count }
        let layout = SceneBundleLayout(header: data.dropLast(payloadBytes), parts: bundle.parts)
        return (bundle.map, layout)
    }

    /// Builds the post-bundle tag and token map from safetensors headers alone without loading tensor payloads.
    static func previewSceneMap(
        entries: [SceneBundleEntryInput], bundleName: String, videoLatentLimit: Int? = nil
    ) throws -> SceneReferenceMap {
        guard !entries.isEmpty else {
            throw StudioError.message("Select at least one RefPack before creating a scene bundle.")
        }
        let (loaded, dropped) = try loadAndDeduplicateHeaders(entries)
        try Task.checkCancellation()
        let assigned = assignIdentifiers(loaded)
        let family = combinedTargetFamily(for: assigned)
        var map = buildReferenceMap(
            assigned: assigned, family: family, bundleName: bundleName, dropped: dropped,
            videoLatentLimit: videoLatentLimit
        )
        var rows = 0
        for pack in loaded {
            for (entry, kind) in zip(pack.entries, pack.entryKinds) {
                if kind == .audio { continue } // A voice never passes through the vision encoder.
                guard kind == .image, let key = entry["vision_key"]?.stringValue,
                      let shape = pack.tensorShapes[key], let count = imageVisionRows(forVisionShape: shape)
                else { return map }
                rows += count
            }
        }
        map.imageVisionRows = rows
        return map
    }

    /// Match h3_components.vision_size and Qwen's 2 × 2 merge of 16-pixel patches.
    static func imageVisionRows(forVisionShape shape: [Int]) -> Int? {
        guard shape.count == 4, shape[0] == 1, shape[1] > 0, shape[2] > 0, shape[3] == 3 else { return nil }
        let height = Double(shape[1]), width = Double(shape[2])
        let rows = (height / 32).rounded(.toNearestOrEven) * (width / 32).rounded(.toNearestOrEven)
        let pixels = rows * 32 * 32
        if pixels < 3136 {
            let scale = sqrt(3136 / (height * width))
            return Int(exactly: ceil(height * scale / 32) * ceil(width * scale / 32))
        }
        if pixels > 12_845_056 {
            let scale = sqrt(12_845_056 / (height * width))
            return Int(exactly: max(1, floor(height * scale / 32)) * max(1, floor(width * scale / 32)))
        }
        return Int(exactly: rows)
    }

    static func visualTokens(forLatentShape shape: [Int]) -> Int {
        guard (4 ... 5).contains(shape.count) else { return 0 }
        let patch = H3ReferenceBudget.shared.latentPatchEdge
        func patches(_ edge: Int) -> Int {
            (max(0, edge) + patch - 1) / patch
        }
        let t = shape.count == 5 ? max(0, shape[2]) : 1
        return t * patches(shape[shape.count - 2]) * patches(shape[shape.count - 1])
    }

    static func audioTokens(forLatentShape shape: [Int]) -> Int {
        shape.count == 4 ? max(0, shape[3]) * H3ReferenceBudget.shared.audioTokensPerTick : 0
    }

    static func validateEntryTensors(
        _ entry: JSONObject, kind: RefPackMediaKind, tensorShapes: [String: [Int]], fileName: String
    ) throws {
        if kind == .audio {
            guard let key = entry["audio_latent_key"]?.stringValue, tensorShapes[key]?.count == 4 else {
                throw StudioError.message("\(fileName) has an audio entry without a valid 4D audio_latent tensor.")
            }
            return
        }
        guard let latentKey = entry["latent_key"]?.stringValue,
              let latentShape = tensorShapes[latentKey], (4 ... 5).contains(latentShape.count), latentShape.first == 1,
              let visionKey = entry["vision_key"]?.stringValue,
              let visionShape = tensorShapes[visionKey], visionShape.count == 4, visionShape.last == 3,
              kind != .image || visionShape.first == 1 else {
            throw StudioError.message("\(fileName) is missing valid \(kind.rawValue) latent or vision tensors.")
        }
    }
}

private extension ReferenceAssetSafetensors {
    struct LoadedPack {
        let input: SceneBundleEntryInput
        let file: SafetensorsFile?
        let tensorShapes: [String: [Int]]
        let name: String
        let target: String
        let sourceTarget: String
        let encoderClass: String
        let entries: [JSONObject]
        let entryKinds: [RefPackMediaKind]
    }

    struct AssignedGroup {
        let index: Int
        let pack: LoadedPack
        var role: RefPackRole {
            pack.input.role
        }

        let number: ReferenceGroupNumbering.Group
    }

    static func defaultBundleName(for outputURL: URL) -> String {
        let filename = outputURL.lastPathComponent
        if filename.hasSuffix(ReferenceAssetPaths.referencesSuffix) {
            return String(filename.dropLast(ReferenceAssetPaths.referencesSuffix.count))
        }
        return filename.hasSuffix(".safetensors") ? String(filename.dropLast(".safetensors".count)) : filename
    }

    static func buildBundle(
        entries: [SceneBundleEntryInput],
        bundleName: String
    ) throws -> (file: SafetensorsFile, map: SceneReferenceMap, parts: [String: SceneBundleLayout.Part]) {
        guard !entries.isEmpty else {
            throw StudioError.message("Select at least one RefPack before creating a scene bundle.")
        }
        let (loaded, dropped) = try loadAndDeduplicate(entries)
        try Task.checkCancellation()
        let assigned = assignIdentifiers(loaded)
        let family = combinedTargetFamily(for: assigned)
        var parts: [String: SceneBundleLayout.Part] = [:]
        let file = buildContainer(assigned: assigned, family: family, bundleName: bundleName, parts: &parts)
        let map = buildReferenceMap(assigned: assigned, family: family, bundleName: bundleName, dropped: dropped)
        return (file, map, parts)
    }

    static func loadAndDeduplicate(_ entries: [SceneBundleEntryInput]) throws -> ([LoadedPack], Int) {
        var seenHashes = Set<String>()
        var loaded: [LoadedPack] = []
        var dropped = 0
        for var input in entries {
            try Task.checkCancellation()
            let rawData = try Data(contentsOf: input.fileURL, options: .mappedIfSafe)
            let digest = SHA256.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
            if !seenHashes.insert(digest).inserted {
                dropped += 1
                continue
            }
            input.contentDigest = digest
            let file = try SafetensorsFile.read(from: rawData)
            let pack = try parseRefPack(
                metadata: file.metadata, tensorShapes: file.tensors.mapValues(\.shape), file: file, input: input
            )
            try validateRoleCompatibility(pack)
            loaded.append(pack)
        }
        return (loaded, dropped)
    }

    static func loadAndDeduplicateHeaders(_ entries: [SceneBundleEntryInput]) throws -> ([LoadedPack], Int) {
        var seenKeys = Set<String>()
        var loaded: [LoadedPack] = []
        var dropped = 0
        for input in entries {
            try Task.checkCancellation()
            let key = input.contentDigest.map { "sha256:\($0)" }
                ?? "path:\(input.fileURL.standardizedFileURL.resolvingSymlinksInPath().path)"
            if !seenKeys.insert(key).inserted {
                dropped += 1
                continue
            }
            let header = try SafetensorsHeader.read(at: input.fileURL)
            let pack = try parseRefPack(
                metadata: header.metadata, tensorShapes: header.tensorShapes, file: nil, input: input
            )
            try validateRoleCompatibility(pack)
            loaded.append(pack)
        }
        return (loaded, dropped)
    }

    static func validateRoleCompatibility(_ pack: LoadedPack) throws {
        if let required = pack.input.role.requiredMediaKind, !pack.entryKinds.allSatisfy({ $0 == required }) {
            throw StudioError.message(
                "Role ‘\(pack.input.role.rawValue)’ requires \(required.rawValue) references, "
                    + "but \(pack.input.fileURL.lastPathComponent) contains incompatible entries."
            )
        }
    }

    static func parseRefPack(
        metadata: [String: String],
        tensorShapes: [String: [Int]],
        file: SafetensorsFile?,
        input: SceneBundleEntryInput
    ) throws -> LoadedPack {
        try ConceptReferenceConfig.validateDescription(input.description)
        let fileName = input.fileURL.lastPathComponent
        guard let rawManifest = metadata[refPackMetaKey],
              let manifest = try JSONValue(parsing: rawManifest).objectValue,
              manifest["format"]?.stringValue == refPackFormat,
              manifest["version"]?.intValue == refPackVersion,
              let target = manifest["target"]?.stringValue,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let name = manifest["name"]?.stringValue, !name.isEmpty,
              let rawEntries = manifest["entries"]?.arrayValue, !rawEntries.isEmpty else {
            throw StudioError.message("\(fileName) is not a valid BExplains RefPack v1 container.")
        }
        var entryObjects: [JSONObject] = []
        var kinds: [RefPackMediaKind] = []
        for rawEntry in rawEntries {
            guard let object = rawEntry.objectValue,
                  let kindRaw = object["kind"]?.stringValue,
                  let kind = RefPackMediaKind(rawValue: kindRaw) else {
                throw StudioError.message("\(fileName) contains an unsupported entry kind.")
            }
            try validateEntryTensors(object, kind: kind, tensorShapes: tensorShapes, fileName: fileName)
            entryObjects.append(object)
            kinds.append(kind)
        }
        return LoadedPack(
            input: input, file: file, tensorShapes: tensorShapes, name: name, target: target,
            sourceTarget: manifest["source_target"]?.stringValue ?? target,
            encoderClass: manifest["encoder_class"]?.stringValue ?? "unspecified",
            entries: entryObjects, entryKinds: kinds
        )
    }

    static func assignIdentifiers(_ packs: [LoadedPack]) -> [AssignedGroup] {
        var numbering = ReferenceGroupNumbering()
        return packs.enumerated().map { index, pack in
            AssignedGroup(
                index: index,
                pack: pack,
                number: numbering.next(role: pack.input.role, entries: pack.entryKinds)
            )
        }
    }

    static func combinedTargetFamily(for groups: [AssignedGroup]) -> String {
        let families = Set(groups.map(\.pack.target))
        if families.isSubset(of: ["h3", "h3_image", "h3_video"]) {
            let hasVideoOrAudio = groups.contains { $0.pack.entryKinds.contains { $0 == .video || $0 == .audio } }
            return hasVideoOrAudio ? "h3_video" : "h3"
        }
        return families.count == 1 ? (families.first ?? "mixed") : "mixed"
    }

    static func buildContainer(
        assigned: [AssignedGroup], family: String, bundleName: String,
        parts: inout [String: SceneBundleLayout.Part]
    ) -> SafetensorsFile {
        var outputTensors: [String: SafetensorsTensor] = [:]
        let keyFieldNames = Set(tensorFields.map { $0 + "_key" })
        let savedGroups: [JSONValue] = assigned.map { group in
            let savedEntries: [JSONValue] = group.pack.entries.enumerated().map { ei, originalEntry in
                var record = JSONObject(originalEntry.pairs.filter { !keyFieldNames.contains($0.key) })
                for field in tensorFields {
                    guard let oldKey = originalEntry[field + "_key"]?.stringValue,
                          let tensor = group.pack.file?.tensors[oldKey] else { continue }
                    let newKey = "groups.\(group.index).entries.\(ei).\(field)"
                    outputTensors[newKey] = tensor
                    if let digest = group.pack.input.contentDigest {
                        parts[newKey] = .init(digest: digest, key: oldKey)
                    }
                    record[field + "_key"] = .string(newKey)
                }
                return .object(record)
            }
            var obj: JSONObject = [
                "role": .string(group.role.rawValue),
                "role_id": .int(group.number.roleID),
                "name": .string(group.pack.name),
                "entries": .array(savedEntries),
                "source_target": .string(group.pack.sourceTarget),
                "encoder_class": .string(group.pack.encoderClass),
                "source_file": .string(group.pack.input.sourceFile ?? group.pack.input.fileURL.lastPathComponent),
                "target": .string(group.pack.target),
            ]
            let trimmedDescription = group.pack.input.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDescription.isEmpty { obj["description"] = .string(trimmedDescription) }
            if let slug = group.pack.input.slug { obj["slug"] = .string(slug) }
            if let subjectID = group.number.subjectID { obj["subject_id"] = .int(subjectID) }
            return .object(obj)
        }
        let manifest: JSONValue = .object([
            "format": .string(referencesFormat),
            "version": .int(referencesVersion),
            "name": .string(bundleName),
            "references": .object(["target": .string(family), "groups": .array(savedGroups)]),
        ])
        return SafetensorsFile(metadata: [referencesMetaKey: manifest.pythonDumps()], tensors: outputTensors)
    }

    static func buildReferenceMap(
        assigned: [AssignedGroup], family: String, bundleName: String, dropped: Int, videoLatentLimit: Int? = nil
    ) -> SceneReferenceMap {
        var visualTokens = 0
        var audioTokens = 0
        let ordered = assigned.sorted {
            ($0.role.presentationBucket, $0.number.subjectID ?? $0.number.roleID, $0.index)
                < ($1.role.presentationBucket, $1.number.subjectID ?? $1.number.roleID, $1.index)
        }
        var groupMaps: [SceneReferenceGroupMap] = []
        var reportLines: [String] = []
        for group in ordered {
            let mediaTags = group.number.tags
            var groupTokens = 0
            var clips: [SceneReferenceGroupMap.Clip] = []
            for (index, (entry, kind)) in zip(group.pack.entries, group.pack.entryKinds).enumerated() {
                if kind == .video, mediaTags.indices.contains(index) {
                    clips.append(.init(
                        tag: mediaTags[index], sourceFrames: entry["original_resampled_frames"]?.intValue,
                        frames: entry["frame_count"]?.intValue
                    ))
                }
                let tokens = entryTokenCount(
                    entry: entry, kind: kind, tensorShapes: group.pack.tensorShapes, videoLatentLimit: videoLatentLimit
                )
                groupTokens += tokens
                if kind == .audio { audioTokens += tokens } else { visualTokens += tokens }
            }
            let labels = formatGroupLabels(group: group, mediaTags: mediaTags)
            reportLines.append(labels.line)
            groupMaps.append(SceneReferenceGroupMap(
                role: group.role, roleID: group.number.roleID, subjectID: group.number.subjectID, name: group.pack.name,
                slug: group.pack.input.slug, description: group.pack.input.description,
                sourceFile: group.pack.input.sourceFile ?? group.pack.input.fileURL.lastPathComponent,
                primaryTag: labels.primary, roleAlias: labels.alias, mediaTags: mediaTags,
                entryKinds: group.pack.entryKinds, tokens: groupTokens,
                clips: clips.isEmpty ? nil : clips
            ))
        }
        let hasAudio = assigned.contains { $0.pack.entryKinds.contains(.audio) }
        return SceneReferenceMap(
            schemaVersion: 1, bundleName: bundleName, target: family, deduplicatedCount: dropped,
            groups: groupMaps, visualTokens: visualTokens, audioTokens: audioTokens,
            hasAudioRef: hasAudio, allowRawPromptWarning: hasAudio ? nil : allowRawPromptWarningText,
            reportLines: reportLines
        )
    }

    static func entryTokenCount(
        entry: JSONObject, kind: RefPackMediaKind, tensorShapes: [String: [Int]], videoLatentLimit: Int? = nil
    ) -> Int {
        if kind == .audio {
            return entry["audio_latent_key"]?.stringValue.flatMap { tensorShapes[$0] }
                .map(audioTokens(forLatentShape:)) ?? 0
        }
        guard var shape = entry["latent_key"]?.stringValue.flatMap({ tensorShapes[$0] }) else { return 0 }
        if kind == .video, shape.count == 5, let videoLatentLimit { shape[2] = min(shape[2], videoLatentLimit) }
        return visualTokens(forLatentShape: shape)
    }

    static func formatGroupLabels(
        group: AssignedGroup, mediaTags: [String]
    ) -> (primary: String, alias: String?, line: String) {
        let joined = mediaTags.joined(separator: ", ")
        switch group.role {
        case .character, .item:
            let alias = "<\(group.role.displayName) \(group.number.roleID)>"
            let primary = "<Subject \(group.number.subjectID ?? group.number.roleID)>"
            return (primary, alias, "\(alias) -> \(primary): \(group.pack.name) -> \(joined)")
        case .subject:
            let primary = "<Subject \(group.number.subjectID ?? group.number.roleID)>"
            return (primary, nil, "subject \(group.number.roleID): \(group.pack.name) -> \(joined)")
        case .outfit, .location, .style, .motion:
            let alias = "<\(group.role.displayName) \(group.number.roleID)>"
            return (alias, alias, "\(alias): \(group.pack.name) -> \(joined)")
        case .video, .audio, .reference:
            let primary = mediaTags.first ?? "\(group.role.rawValue) \(group.number.roleID)"
            return (primary, nil, "\(group.role.rawValue) \(group.number.roleID): \(group.pack.name) -> \(joined)")
        }
    }
}
