import ConceptCore
import CryptoKit
import Foundation

struct SafetensorsTensor: Equatable, Sendable {
    let dtype: String
    let shape: [Int]
    let data: Data

    static func elementSize(for dtype: String) -> Int? {
        switch dtype {
        case "BOOL", "U8", "I8", "F8_E5M2", "F8_E4M3": 1
        case "I16", "U16", "F16", "BF16": 2
        case "I32", "U32", "F32": 4
        case "I64", "U64", "F64": 8
        default: nil
        }
    }

    static func expectedByteCount(dtype: String, shape: [Int]) throws -> Int {
        guard let unit = elementSize(for: dtype) else {
            throw StudioError.message("Unsupported safetensors dtype ‘\(dtype)’.")
        }
        var count = 1
        for dim in shape {
            guard dim >= 0 else { throw StudioError.message("Safetensors shape contains negative dimension \(dim).") }
            let (product, overflow) = count.multipliedReportingOverflow(by: dim)
            guard !overflow else { throw StudioError.message("Safetensors tensor shape overflows addressable memory.") }
            count = product
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: unit)
        guard !overflow else { throw StudioError.message("Safetensors tensor byte size overflows addressable memory.") }
        return bytes
    }
}

struct SafetensorsFile: Equatable, Sendable {
    static let maxHeaderBytes: UInt64 = 100_000_000

    var metadata: [String: String] = [:]
    var tensors: [String: SafetensorsTensor] = [:]

    static func read(from url: URL) throws -> SafetensorsFile {
        try read(from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func read(from data: Data) throws -> SafetensorsFile {
        guard data.count >= 8 else {
            throw StudioError.message("File is too short to be a valid safetensors container.")
        }
        var headerLengthLE: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &headerLengthLE) { dst in
            data.copyBytes(to: dst, from: 0 ..< 8)
        }
        let headerLength = UInt64(littleEndian: headerLengthLE)
        guard headerLength > 0, headerLength <= maxHeaderBytes, headerLength <= UInt64(data.count - 8) else {
            throw StudioError.message("Safetensors header length is invalid or truncated.")
        }
        let headerEnd = 8 + Int(headerLength)
        guard let header = try JSONValue(parsing: data.subdata(in: 8 ..< headerEnd)).objectValue else {
            throw StudioError.message("Safetensors header is not a JSON object.")
        }
        let payloadLength = data.count - headerEnd
        let metadata = try parseMetadata(from: header)
        let tensors = try parseTensors(from: header, data: data, payloadStart: headerEnd, payloadLength: payloadLength)
        return SafetensorsFile(metadata: metadata, tensors: tensors)
    }

    func serialized() throws -> Data {
        var header = JSONObject()
        if !metadata.isEmpty {
            let pairs = metadata.keys.sorted().map { ($0, JSONValue.string(metadata[$0] ?? "")) }
            header["__metadata__"] = .object(JSONObject(pairs))
        }
        let sortedKeys = tensors.keys.sorted()
        var totalBytes = 0
        for key in sortedKeys {
            guard let tensor = tensors[key] else { continue }
            let expected = try SafetensorsTensor.expectedByteCount(dtype: tensor.dtype, shape: tensor.shape)
            guard tensor.data.count == expected else {
                throw StudioError.message(
                    "Tensor ‘\(key)’ byte count (\(tensor.data.count)) does not match \(tensor.dtype) \(tensor.shape)."
                )
            }
            totalBytes += expected
        }
        var payload = Data(capacity: totalBytes)
        var offset = 0
        for key in sortedKeys {
            guard let tensor = tensors[key] else { continue }
            let start = offset
            let end = start + tensor.data.count
            offset = end
            header[key] = .object([
                "dtype": .string(tensor.dtype),
                "shape": .array(tensor.shape.map(JSONValue.int)),
                "data_offsets": .array([.int(start), .int(end)]),
            ])
            payload.append(tensor.data)
        }
        var headerBytes = JSONValue.object(header).pythonDumpsData()
        let remainder = headerBytes.count % 8
        if remainder != 0 { headerBytes.append(contentsOf: [UInt8](repeating: 0x20, count: 8 - remainder)) }
        var headerLenLE = UInt64(headerBytes.count).littleEndian
        var output = Data(capacity: 8 + headerBytes.count + payload.count)
        withUnsafeBytes(of: &headerLenLE) { output.append(contentsOf: $0) }
        output.append(headerBytes)
        output.append(payload)
        return output
    }

    func write(to url: URL) throws {
        try AtomicFile.write(serialized(), to: url)
    }

    private static func parseMetadata(from header: JSONObject) throws -> [String: String] {
        guard let metaValue = header["__metadata__"] else { return [:] }
        guard let metaObject = metaValue.objectValue else {
            throw StudioError.message("Safetensors __metadata__ must be a JSON object.")
        }
        var result: [String: String] = [:]
        for (key, value) in metaObject.pairs {
            guard let text = value.stringValue else {
                throw StudioError.message("Safetensors metadata entry ‘\(key)’ must be a string.")
            }
            result[key] = text
        }
        return result
    }

    private static func parseTensors(
        from header: JSONObject,
        data: Data,
        payloadStart: Int,
        payloadLength: Int
    ) throws -> [String: SafetensorsTensor] {
        struct Span { let key: String; let start: Int; let end: Int }
        var spans: [Span] = []
        var tensors: [String: SafetensorsTensor] = [:]
        for (key, value) in header.pairs where key != "__metadata__" {
            guard let info = value.objectValue,
                  let dtype = info["dtype"]?.stringValue,
                  let shapeValues = info["shape"]?.arrayValue,
                  let offsets = info["data_offsets"]?.arrayValue, offsets.count == 2,
                  let start = offsets[0].intValue, let end = offsets[1].intValue else {
                throw StudioError.message("Malformed tensor descriptor ‘\(key)’ in safetensors header.")
            }
            let shape = try shapeValues.map { item -> Int in
                guard let dim = item.intValue else {
                    throw StudioError.message("Non-integer dimension in tensor ‘\(key)’.")
                }
                return dim
            }
            let expectedBytes = try SafetensorsTensor.expectedByteCount(dtype: dtype, shape: shape)
            guard start >= 0, end >= start, end <= payloadLength, (end - start) == expectedBytes else {
                throw StudioError.message("Out-of-bounds or mismatched data_offsets for tensor ‘\(key)’.")
            }
            spans.append(Span(key: key, start: start, end: end))
            tensors[key] = SafetensorsTensor(
                dtype: dtype,
                shape: shape,
                data: data.subdata(in: (payloadStart + start) ..< (payloadStart + end))
            )
        }
        var cursor = 0
        for span in spans.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            guard span.start >= cursor else {
                throw StudioError.message("Overlapping tensor payload offsets at ‘\(span.key)’.")
            }
            cursor = span.end
        }
        return tensors
    }
}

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
        for assets: [BuiltReferenceAsset], in projectDirectory: URL
    ) -> [SceneBundleEntryInput] {
        var result: [SceneBundleEntryInput] = []
        for asset in assets {
            if let visualURL = asset.artifactURL(kind: ReferenceAssetArtifact.kindRefPackVisual, in: projectDirectory) {
                result.append(SceneBundleEntryInput(
                    fileURL: visualURL, role: asset.receipt.role,
                    sourceFile: "\(asset.slug).safetensors", slug: asset.slug, description: asset.receipt.description
                ))
            }
            if let audioURL = asset.artifactURL(kind: ReferenceAssetArtifact.kindRefPackAudio, in: projectDirectory) {
                result.append(SceneBundleEntryInput(
                    fileURL: audioURL,
                    role: .audio,
                    sourceFile: "\(asset.slug)-audio.safetensors",
                    slug: asset.slug,
                    description: asset.receipt.description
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
        if shape.count == 5 {
            return max(0, shape[2]) * ((max(0, shape[3]) + 1) / 2) * ((max(0, shape[4]) + 1) / 2)
        }
        if shape.count == 4 {
            return ((max(0, shape[2]) + 1) / 2) * ((max(0, shape[3]) + 1) / 2)
        }
        return 0
    }

    static func audioTokens(forLatentShape shape: [Int]) -> Int {
        shape.count == 4 ? max(0, shape[3]) * 2 : 0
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
        let role: RefPackRole
        let roleID: Int
        let subjectID: Int?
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
        var usedSubjects = Set<Int>()
        var usedRoles: [RefPackRole: Set<Int>] = [:]
        return packs.enumerated().map { index, pack in
            let role = pack.input.role
            let used = role == .subject ? usedSubjects : (usedRoles[role] ?? [])
            let roleID = firstFreePositive(excluding: used)
            var subjectID: Int?
            if role.isSubjectRole {
                let sid = role == .subject ? roleID : firstFreePositive(excluding: usedSubjects)
                subjectID = sid
                usedSubjects.insert(sid)
            }
            usedRoles[role, default: []].insert(roleID)
            return AssignedGroup(index: index, pack: pack, role: role, roleID: roleID, subjectID: subjectID)
        }
    }

    static func firstFreePositive(excluding used: Set<Int>) -> Int {
        var candidate = 1
        while used.contains(candidate) {
            candidate += 1
        }
        return candidate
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
                "role_id": .int(group.roleID),
                "name": .string(group.pack.name),
                "entries": .array(savedEntries),
                "source_target": .string(group.pack.sourceTarget),
                "encoder_class": .string(group.pack.encoderClass),
                "source_file": .string(group.pack.input.sourceFile ?? group.pack.input.fileURL.lastPathComponent),
                "target": .string(group.pack.target),
            ]
            if let subjectID = group.subjectID { obj["subject_id"] = .int(subjectID) }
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
        var entryLabels: [String: String] = [:]
        var counters: [RefPackMediaKind: Int] = [.image: 0, .video: 0, .audio: 0]
        var visualTokens = 0
        var audioTokens = 0
        var groupTokens = [Int](repeating: 0, count: assigned.count)
        for kind in [RefPackMediaKind.image, .video, .audio] {
            for group in assigned {
                for (ei, entryKind) in group.pack.entryKinds.enumerated() where entryKind == kind {
                    let count = (counters[kind] ?? 0) + 1
                    counters[kind] = count
                    let prefix = kind == .image ? "Picture" : (kind == .video ? "Video" : "Audio")
                    entryLabels["\(group.index):\(ei)"] = "<\(prefix) \(count)>"
                    let tokens = entryTokenCount(entry: group.pack.entries[ei], kind: kind, file: group.pack.file)
                    groupTokens[group.index] += tokens
                    if kind == .audio { audioTokens += tokens } else { visualTokens += tokens }
                }
            }
        }
        let ordered = assigned.sorted {
            ($0.role.presentationRank, $0.subjectID ?? $0.roleID, $0.index)
                < ($1.role.presentationRank, $1.subjectID ?? $1.roleID, $1.index)
        }
        var groupMaps: [SceneReferenceGroupMap] = []
        var reportLines: [String] = []
        for group in ordered {
            let mediaTags = (0 ..< group.pack.entries.count).compactMap { entryLabels["\(group.index):\($0)"] }
            let labels = formatGroupLabels(group: group, mediaTags: mediaTags)
            reportLines.append(labels.line)
            groupMaps.append(SceneReferenceGroupMap(
                role: group.role, roleID: group.roleID, subjectID: group.subjectID, name: group.pack.name,
                slug: group.pack.input.slug, description: group.pack.input.description,
                sourceFile: group.pack.input.sourceFile ?? group.pack.input.fileURL.lastPathComponent,
                primaryTag: labels.primary, roleAlias: labels.alias, mediaTags: mediaTags,
                entryKinds: group.pack.entryKinds, tokens: groupTokens[group.index]
            ))
        }
        let hasAudio = (counters[.audio] ?? 0) > 0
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
        case .character:
            let alias = "<Character \(group.roleID)>", primary = "<Subject \(group.subjectID ?? group.roleID)>"
            return (primary, alias, "\(alias) -> \(primary): \(group.pack.name) -> \(joined)")
        case .item:
            let alias = "<Item \(group.roleID)>", primary = "<Subject \(group.subjectID ?? group.roleID)>"
            return (primary, alias, "\(alias) -> \(primary): \(group.pack.name) -> \(joined)")
        case .subject:
            let primary = "<Subject \(group.subjectID ?? group.roleID)>"
            return (primary, nil, "subject \(group.roleID): \(group.pack.name) -> \(joined)")
        case .outfit, .location, .style, .motion:
            let alias = "<\(group.role.shortLabel) \(group.roleID)>"
            return (alias, alias, "\(alias): \(group.pack.name) -> \(joined)")
        case .video, .audio, .reference:
            let primary = mediaTags.first ?? "\(group.role.rawValue) \(group.roleID)"
            return (primary, nil, "\(group.role.rawValue) \(group.roleID): \(group.pack.name) -> \(joined)")
        }
    }
}
