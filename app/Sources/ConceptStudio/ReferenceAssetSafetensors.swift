import ConceptCore
import CryptoKit
import Foundation
import ShotsMedia

struct SceneBundleEntryInput: Equatable, Sendable {
    let fileURL: URL
    let role: RefPackRole
    var sourceFile: String?
    var slug: String?
    var description = ""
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

    enum CodingKeys: String, CodingKey {
        case role, name, slug, description, tokens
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
            let override = descriptions[asset.slug]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let description = override.isEmpty ? asset.receipt.description : override
            if let visualURL = asset.artifactURL(for: .refpackVisual) {
                result.append(SceneBundleEntryInput(
                    fileURL: visualURL, role: asset.receipt.role,
                    sourceFile: "\(asset.slug).safetensors", slug: asset.slug, description: description
                ))
            }
            if let audioURL = asset.artifactURL(for: .refpackAudio) {
                result.append(SceneBundleEntryInput(
                    fileURL: audioURL,
                    role: .audio,
                    sourceFile: "\(asset.slug)-audio.safetensors",
                    slug: asset.slug,
                    description: description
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
        let assembled = try buildBundle(entries: entries, bundleName: resolvedName)
        try assembled.file.write(to: outputURL)
        if let writeMapURL {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try AtomicFile.write(encoder.encode(assembled.map), to: writeMapURL)
        }
        return assembled.map
    }

    static func previewSceneMap(entries: [SceneBundleEntryInput], bundleName: String) throws -> SceneReferenceMap {
        try buildBundle(entries: entries, bundleName: bundleName).map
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
}

private extension ReferenceAssetSafetensors {
    struct LoadedPack {
        let input: SceneBundleEntryInput
        let file: SafetensorsFile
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
    ) throws -> (file: SafetensorsFile, map: SceneReferenceMap) {
        guard !entries.isEmpty else {
            throw StudioError.message("Select at least one RefPack before creating a scene bundle.")
        }
        let (loaded, dropped) = try loadAndDeduplicate(entries)
        try Task.checkCancellation()
        let assigned = assignIdentifiers(loaded)
        let family = combinedTargetFamily(for: assigned)
        let file = buildContainer(assigned: assigned, family: family, bundleName: bundleName)
        let map = buildReferenceMap(assigned: assigned, family: family, bundleName: bundleName, dropped: dropped)
        return (file, map)
    }

    static func loadAndDeduplicate(_ entries: [SceneBundleEntryInput]) throws -> ([LoadedPack], Int) {
        var seenHashes = Set<String>()
        var loaded: [LoadedPack] = []
        var dropped = 0
        for input in entries {
            try Task.checkCancellation()
            let rawData = try Data(contentsOf: input.fileURL, options: .mappedIfSafe)
            let digest = SHA256.hash(data: rawData).map { String(format: "%02x", $0) }.joined()
            if !seenHashes.insert(digest).inserted {
                dropped += 1
                continue
            }
            let pack = try parseRefPack(file: SafetensorsFile.read(from: rawData), input: input)
            if let required = input.role.requiredMediaKind, !pack.entryKinds.allSatisfy({ $0 == required }) {
                throw StudioError.message(
                    "Role ‘\(input.role.rawValue)’ requires \(required.rawValue) references, "
                        + "but \(input.fileURL.lastPathComponent) contains incompatible entries."
                )
            }
            loaded.append(pack)
        }
        return (loaded, dropped)
    }

    static func parseRefPack(file: SafetensorsFile, input: SceneBundleEntryInput) throws -> LoadedPack {
        let fileName = input.fileURL.lastPathComponent
        guard let rawManifest = file.metadata[refPackMetaKey],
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
            try validateEntryTensors(object, kind: kind, file: file, fileName: fileName)
            entryObjects.append(object)
            kinds.append(kind)
        }
        return LoadedPack(
            input: input, file: file, name: name, target: target,
            sourceTarget: manifest["source_target"]?.stringValue ?? target,
            encoderClass: manifest["encoder_class"]?.stringValue ?? "unspecified",
            entries: entryObjects, entryKinds: kinds
        )
    }

    static func validateEntryTensors(
        _ entry: JSONObject, kind: RefPackMediaKind, file: SafetensorsFile, fileName: String
    ) throws {
        if kind == .audio {
            guard let key = entry["audio_latent_key"]?.stringValue, file.tensors[key]?.shape.count == 4 else {
                throw StudioError.message("\(fileName) has an audio entry without a valid 4D audio_latent tensor.")
            }
            return
        }
        guard let latentKey = entry["latent_key"]?.stringValue,
              let latent = file.tensors[latentKey], (4 ... 5).contains(latent.shape.count), latent.shape.first == 1,
              let visionKey = entry["vision_key"]?.stringValue,
              let vision = file.tensors[visionKey], vision.shape.count == 4, vision.shape.last == 3,
              kind != .image || vision.shape.first == 1 else {
            throw StudioError.message("\(fileName) is missing valid \(kind.rawValue) latent or vision tensors.")
        }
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

    static func buildContainer(assigned: [AssignedGroup], family: String, bundleName: String) -> SafetensorsFile {
        var outputTensors: [String: SafetensorsTensor] = [:]
        let keyFieldNames = Set(tensorFields.map { $0 + "_key" })
        let savedGroups: [JSONValue] = assigned.map { group in
            let savedEntries: [JSONValue] = group.pack.entries.enumerated().map { ei, originalEntry in
                var record = JSONObject(originalEntry.pairs.filter { !keyFieldNames.contains($0.key) })
                for field in tensorFields {
                    guard let oldKey = originalEntry[field + "_key"]?.stringValue,
                          let tensor = group.pack.file.tensors[oldKey] else { continue }
                    let newKey = "groups.\(group.index).entries.\(ei).\(field)"
                    outputTensors[newKey] = tensor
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
        assigned: [AssignedGroup], family: String, bundleName: String, dropped: Int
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
            for (entry, kind) in zip(group.pack.entries, group.pack.entryKinds) {
                let tokens = entryTokenCount(entry: entry, kind: kind, file: group.pack.file)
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
                entryKinds: group.pack.entryKinds, tokens: groupTokens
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

    static func entryTokenCount(entry: JSONObject, kind: RefPackMediaKind, file: SafetensorsFile) -> Int {
        if kind == .audio {
            return entry["audio_latent_key"]?.stringValue.flatMap { file.tensors[$0]?.shape }
                .map(audioTokens(forLatentShape:)) ?? 0
        }
        return entry["latent_key"]?.stringValue.flatMap { file.tensors[$0]?.shape }
            .map(visualTokens(forLatentShape:)) ?? 0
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
