import ConceptCore
import CryptoKit
import Foundation
import ShotsMedia

/// One reviewed ClipLoops run. A saved run is different from a single Shots refinement latent.
struct CockpitServerlessRequest: Equatable {
    struct File: Equatable {
        let name: String
        let source: RefPackPublishing.File
        let upload: Bool
    }

    let graph: JSONObject
    let stage: H3CockpitGraph.Stage
    let route: ServerlessRenderRoute
    let stateKey: String
    let files: [File]
    let notify: Bool
    let chime: Bool

    static func stateURL(in project: URL, key: String) throws -> URL {
        guard key.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              let url = ReferenceAssetPaths.confinedURL(
                  relativePath: ".conceptstudio/cockpit/runs/\(key).h3run", in: project, requireExisting: false
              ) else { throw StudioError.message("Restore the saved Cockpit run folder.") }
        return url
    }

    private static func stateKey(_ graph: H3CockpitGraph.Draft) throws -> String {
        let sections = ["project", "scene", "shot", "run_name"].map { key in
            graph.input("15", key)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let context = sections.prefix(3).filter { !$0.isEmpty }
        guard let name = sections.last, !name.isEmpty, context.count == 0 || context.count == 3,
              sections.filter({ !$0.isEmpty }).allSatisfy({
                  $0.first != "." && $0.wholeMatch(of: /[\w .+()·–\-]{1,160}/) != nil
              }), let number = graph.input("15", "run_number")?.intValue, (0 ... 999_999).contains(number) else {
            throw StudioError.message("Choose a run name and number. Fill in project, scene and shot together.")
        }
        let draft = graph.input("15", "draft")?.boolValue == true
        let data = try JSONEncoder().encode(sections + [String(number), String(draft)])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(graph raw: JSONObject, stage: H3CockpitGraph.Stage, project: URL) throws {
        guard stage != .gptImageOnly, raw["111"] == nil else {
            throw StudioError.message("For GPT Image plates, connect your own ComfyUI server with image access.")
        }
        guard raw["127"] == nil else {
            throw StudioError.message("Prepare the scene with your shot prompt model or choose My shot prompts.")
        }
        try H3CockpitGraph.checkStockSampling(in: raw)
        var graph = H3CockpitGraph.Draft(raw)
        notify = graph.input("87", "browser_notification")?.boolValue == true
        chime = graph.input("87", "sound")?.boolValue == true
        guard (graph.input("87", "ntfy_topic")?.stringValue ?? "").isEmpty else {
            throw StudioError.message("Use your own ComfyUI server for ntfy delivery, or clear the topic.")
        }
        graph.nodes["87"] = nil // Studio handles local notifications and sound after verified delivery.
        try H3CockpitGraph.checkCockpitControls(graph.nodes)
        try Self.rebuildLoRAs(in: &graph)
        let variant: H3VideoVariant = try stage == .assembleOnly ? .fl2va : H3VideoVariant(graph: graph.nodes)
        route = .cockpit(variant)
        self.stage = stage
        let reroll = graph.input("71", "action") == .string("reroll last")
        let nextFree = stage.generates && !reroll && graph.input("15", "next_free") == .bool(true)
            && graph.input("35", "first_shot") == .int(1)
        var key = try Self.stateKey(graph)
        var prior = try Self.stateURL(in: project, key: key)
        while nextFree, FileManager.default.fileExists(atPath: prior.path) {
            let number = graph.input("15", "run_number")?.intValue ?? 0
            graph.set("15", "run_number", .int(number + 1))
            key = try Self.stateKey(graph)
            prior = try Self.stateURL(in: project, key: key)
        }
        stateKey = key
        graph.set("15", "next_free", .bool(false))
        var sources: [String: URL] = [:]
        if FileManager.default.fileExists(atPath: prior.path) {
            sources["run"] = prior
        } else if !stage.generates || reroll {
            throw StudioError.message("Choose the number of a run saved in this project before continuing.")
        }

        try Self.captureInputs(graph, variant: variant, in: project, sources: &sources)
        if stage.generates { try Self.bindReferences(in: &graph, sources: sources) }
        self.graph = graph.nodes
        var remaining = ServerlessPost.inlineBudget(reserved: JSONValue.object(graph.nodes).pythonDumpsData().count)
        guard remaining > 0 else { throw StudioError.message("Reduce the size of the Cockpit graph.") }
        files = try sources.keys.sorted().map { name in
            guard let url = sources[name], let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  bytes > 0 else { throw StudioError.message("Restore the saved Cockpit files before rendering.") }
            let digest = try RunArtifacts.sha256(of: url)
            guard name == "run" || url.lastPathComponent.hasPrefix(digest + ".") else {
                throw StudioError.message("The local input \(name) changed. Select it again.")
            }
            let path = name == "run" ? digest + ".h3run" : url.lastPathComponent
            let encoded = (bytes + 2) / 3 * 4
            let upload = encoded > remaining
            if !upload { remaining -= encoded }
            return File(
                name: name,
                source: .init(url: url, path: path, sha256: digest, bytes: bytes),
                upload: upload
            )
        }
    }

    private static func rebuildLoRAs(in graph: inout H3CockpitGraph.Draft) throws {
        if graph.nodes["155"] != nil {
            guard let rows = graph.value(CockpitLoRAValues.rows)?.objectValue?["__value__"]?.arrayValue else {
                throw StudioError.message("Check the Cockpit LoRA list.")
            }
            let enabled = try rows.compactMap { value -> JSONValue? in
                guard let row = value.objectValue, let active = row["active"]?.boolValue else {
                    throw StudioError.message("Check the Cockpit LoRA settings.")
                }
                guard active else { return nil }
                guard let name = row["name"]?.stringValue, let strength = row["strength"]?.doubleValue,
                      let clip = (row["clipStrength"] ?? row["strength"])?.doubleValue else {
                    throw StudioError.message("Check the selected LoRA and its strengths.")
                }
                return .object([
                    "name": .string(name),
                    "strength": .double(strength),
                    "clipStrength": .double(clip),
                    "active": .bool(true),
                ])
            }
            let cleaned = try CockpitLoRAValues.couple(
                at: CockpitLoRAValues.rows,
                value: .array(enabled),
                previous: nil
            )
            for (address, value) in cleaned {
                graph.set(address, value)
            }
            graph.set("155", "__lm_autocomplete_meta_text", .object([
                "version": .int(1), "textWidgetName": .string("text"),
            ]))
        }
    }

    private static func captureInputs(
        _ graph: H3CockpitGraph.Draft, variant: H3VideoVariant, in project: URL, sources: inout [String: URL]
    ) throws {
        func capture(_ name: String, extensions: [String]) throws {
            let file = String(name.split(separator: "/").last ?? "")
            let digest = String(file.prefix(64))
            guard digest.wholeMatch(of: /[a-f0-9]{64}/) != nil,
                  extensions.contains(String(file.dropFirst(65))), file.hasPrefix(digest + "."),
                  file == name || name == "conceptstudio/" + file,
                  let url = ReferenceAssetPaths.confinedURL(
                      relativePath: ".conceptstudio/cockpit/inputs/" + file, in: project, requireExisting: true
                  ) else {
                throw StudioError.message("Choose the local file for “\(name)” in Cockpit or use its ComfyUI server.")
            }
            sources[name] = url
        }

        for node in ["88", "90", "92", "94", "96", "98", "100", "106"] where graph.nodes[node] != nil {
            let field = node == "106" ? "audio" : node == "100" ? "video" : "image"
            let name = graph.input(node, field)?.stringValue ?? ""
            try capture(name, extensions: Self.mediaExtensions(field))
        }
        for row in graph.value(CockpitLoRAValues.rows)?.objectValue?["__value__"]?.arrayValue ?? []
            where row.objectValue?["active"] == .bool(true) {
            let name = row.objectValue?["name"]?.stringValue ?? ""
            guard name.hasPrefix("conceptstudio/") else {
                throw StudioError.message("Choose a local LoRA or connect the ComfyUI server that holds it.")
            }
            try capture(name, extensions: ["safetensors"])
        }
        for (field, value) in graph.nodes["192"]?.objectValue?["inputs"]?.objectValue?.pairs ?? []
            where field.hasPrefix("item_") && value != .string("(none)") {
            guard let name = value.stringValue, name.hasPrefix("refpack: conceptstudio/"), variant == .ref2va else {
                throw StudioError.message("Choose Ref2VA and a local RefPack in Cockpit.")
            }
            try capture(String(name.dropFirst("refpack: ".count)), extensions: ["references.safetensors"])
        }
    }

    static func mediaExtensions(_ field: String) -> [String] {
        switch field {
        case "audio": ["wav", "flac", "aiff", "aif", "m4a", "mp3"]
        case "video": ["mp4", "mov"]
        default: ["png", "jpg", "jpeg", "webp"]
        }
    }

    func payload(pins: [String: RenderHubFile] = [:]) throws -> JSONObject {
        var input: JSONObject = ["graph": .object(graph), "stage": .string(stage.rawValue)]
        var assets = JSONObject()
        for item in files {
            let file = item.source
            let value: JSONValue
            if item.upload {
                guard let pin = pins[file.sha256], pin.bytes == file.bytes, pin.sha256 == file.sha256 else {
                    throw StudioError.message("Check access to the private Cockpit files.")
                }
                value = pin.value
            } else {
                let data = try Data(contentsOf: file.url)
                guard data.count == file.bytes,
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
                    throw StudioError.message("A reviewed Cockpit file changed. Prepare it again.")
                }
                value = .object(["sha256": .string(file.sha256), "data": .string(data.base64EncodedString())])
            }
            if item.name == "run" { input["run"] = value } else { assets[item.name] = value }
        }
        input["assets"] = .object(assets)
        return input
    }
}

extension H3CockpitRun {
    func savedCockpitFiles(matching regex: Regex<Substring>) -> [String] {
        guard let folder = ReferenceAssetPaths.confinedURL(
            relativePath: ".conceptstudio/cockpit/inputs", in: project
        ), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.wholeMatch(of: regex) != nil }.sorted()
    }

    func serverlessChoices(for field: H3CockpitField) -> [String]? {
        if usesCockpitQueue, let address = field.address {
            if field.id == "41.unet_name" {
                let name = try? H3CockpitGraph.bundled().value(at: address)?.stringValue
                return [name, ShotPlan.referenceCheckpoint].compactMap(\.self)
            }
            if address.node == "192", address.input.hasPrefix("item_") {
                let packs = savedCockpitFiles(matching: /[0-9a-f]{64}\.references\.safetensors/)
                return ["(none)"] + packs.map { "refpack: conceptstudio/" + $0 }
            }
            if [.image, .audio, .video].contains(field.kind) {
                let extensions = CockpitServerlessRequest.mediaExtensions(address.input)
                return savedCockpitFiles(matching: /[0-9a-f]{64}\.[a-z0-9]+/).filter {
                    extensions.contains(($0 as NSString).pathExtension)
                }
            }
            if field.kind == .modelFile, let value = try? H3CockpitGraph.bundled().value(at: address)?.stringValue {
                return [value]
            }
        }
        return nil
    }

    var usesCockpitQueue: Bool {
        let text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || managedRental?.waitsForPod(at: text) == true { return true }
        guard let url = URL(string: text) else { return false }
        return managedRental?.managedPodID(at: url) != nil
    }

    func cockpitRequest() throws -> CockpitServerlessRequest {
        guard !demo, !hasPending, let graph, let inputs else {
            throw StudioError.message("Check the previous Cockpit take before preparing another.")
        }
        let raw = try graph.prompt(for: inputs, stage: stage, branches: branches, overrides: overrides)
        return try CockpitServerlessRequest(graph: raw, stage: stage, project: project)
    }

    func retainCockpitInput(_ source: URL, field: H3CockpitField) throws {
        let scope = source.startAccessingSecurityScopedResource()
        defer { if scope { source.stopAccessingSecurityScopedResource() } }
        let adapter = field.kind == .loras
        let pack = field.address?.node == "192"
        let ext = pack ? "references.safetensors" : source.pathExtension.lowercased()
        if adapter || pack {
            guard source.pathExtension.lowercased() == "safetensors" else {
                throw StudioError.message("Choose an H3 safetensors file.")
            }
            if adapter {
                guard try HubImportedAdapter.inspectAdapter(source, metadata: []).model == .h3 else {
                    throw StudioError.message("Choose an H3 video LoRA.")
                }
            } else {
                _ = try CockpitServerlessRequest.referenceGroups(at: source)
            }
        } else {
            guard CockpitServerlessRequest.mediaExtensions(field.address?.input ?? "").contains(ext) else {
                throw StudioError.message("Choose a supported image, clip or soundtrack.")
            }
        }
        let digest = try RunArtifacts.sha256(of: source)
        let name = digest + "." + ext
        guard let target = ReferenceAssetPaths.confinedURL(
            relativePath: ".conceptstudio/cockpit/inputs/" + name, in: project, requireExisting: false
        ) else { throw StudioError.message("Restore the Cockpit inputs folder.") }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(
            at: source,
            to: target
        ) }
        guard try RunArtifacts.sha256(of: target) == digest else {
            throw StudioError.message("Select the original Cockpit file again.")
        }
        if adapter {
            var rows = value(for: field)?.objectValue?["__value__"]?.arrayValue ?? []
            rows.append(.object([
                "name": .string("conceptstudio/" + name), "active": .bool(true),
                "strength": .double(1), "clipStrength": .double(1),
            ]))
            setValue(.array(rows), for: field)
        } else {
            setValue(.string(pack ? "refpack: conceptstudio/" + name : name), for: field)
        }
    }
}

extension CockpitServerlessRequest {
    static func referenceGroups(at source: URL) throws -> [JSONValue] {
        let header = try SafetensorsHeader.read(at: source)
        guard let text = header.metadata[ReferenceAssetSafetensors.referencesMetaKey],
              let bundle = try JSONValue(parsing: text).objectValue,
              bundle["format"] == .string(ReferenceAssetSafetensors.referencesFormat),
              bundle["version"] == .int(ReferenceAssetSafetensors.referencesVersion),
              let references = bundle["references"]?.objectValue,
              let target = references["target"]?.stringValue, ["h3", "h3_video"].contains(target),
              let groups = references["groups"]?.arrayValue, !groups.isEmpty else {
            throw StudioError.message("Choose a compiled H3 RefPack bundle (.references.safetensors).")
        }
        return groups
    }

    /// Empty sections would cause ClipLoops to invoke its local prompt writer on the paid worker.
    private static func bindReferences(in graph: inout H3CockpitGraph.Draft, sources: [String: URL]) throws {
        let supplied = graph.input("35", "reference_sections")?.stringValue ?? ""
        guard supplied.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        var numbering = ReferenceGroupNumbering()
        var map = ShotReferenceMap()
        var seen = Set<URL>()
        let slots = graph.nodes["192"]?.objectValue?["inputs"]?.objectValue ?? [:]
        for key in slots.keys.sorted() where key.hasPrefix("item_") {
            guard let value = slots[key]?.stringValue, value.hasPrefix("refpack: "),
                  let source = sources[String(value.dropFirst("refpack: ".count))],
                  seen.insert(source).inserted else { continue }
            for item in try referenceGroups(at: source) {
                guard let group = item.objectValue, let kind = group["role"]?.stringValue,
                      let role = ReferenceAssetRole(rawValue: kind),
                      let entries = group["entries"]?.arrayValue, !entries.isEmpty else {
                    throw StudioError.message("Check the roles in the selected RefPacks.")
                }
                let media = try entries.map { entry -> ReferenceMediaKind in
                    guard let kind = entry.objectValue?["kind"]?.stringValue,
                          let type = ReferenceMediaKind(rawValue: kind) else {
                        throw StudioError.message("Check the media types in the selected RefPacks.")
                    }
                    return type
                }
                let assigned = numbering.next(role: role, entries: media)
                map.groups.append(.init(
                    slug: "\(key)-\(map.groups.count)", name: group["name"]?.stringValue ?? role.displayName,
                    role: role, roleID: assigned.roleID, subjectID: assigned.subjectID,
                    subjectTag: assigned.subjectID.map { "<Subject \($0)>" },
                    roleAlias: group["alias"]?.stringValue ?? role.aliasTag(roleID: assigned.roleID),
                    tags: assigned.tags,
                    mediaKinds: media, description: group["description"]?.stringValue ?? ""
                ))
            }
        }
        let pictures = slots.keys.filter { $0.hasPrefix("picture_") }
        for (index, slot) in pictures.sorted().enumerated() {
            guard slot == "picture_\(index + 1)" else {
                throw StudioError.message("Add reference pictures in order, starting with Reference 1.")
            }
            let number = numbering.next(role: .reference, entries: [.image])
            map.groups.append(.init(
                slug: slot, name: "Picture input \(index + 1)", role: .reference,
                roleID: number.roleID, tags: number.tags, mediaKinds: [.image]
            ))
        }
        guard !map.isEmpty else { return }
        if let labels = slots["labels"]?.stringValue {
            applyReferenceLabels(labels, to: &map)
        }
        let sections = ShotPromptCompiler.sharedReferenceSections(for: map).joined(separator: "\n\n")
        graph.set("35", "reference_sections", .string(sections))
    }

    private static func applyReferenceLabels(_ labels: String, to map: inout ShotReferenceMap) {
        func key(_ string: String) -> String {
            string.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>")).lowercased()
        }
        for line in labels.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let label = key(parts[0])
            let candidates = map.groups.indices.filter { index in
                let group = map.groups[index]
                var names = [group.name, group.roleAlias ?? "\(group.role.displayName) \(group.roleID)"]
                if group.slug.hasPrefix("picture_") { names += group.tags }
                return names.contains { key($0) == label }
            }
            guard candidates.count == 1, let index = candidates.first else { continue }
            let text = parts[1].trimmingCharacters(in: .whitespaces)
            if !text.isEmpty {
                map.groups[index].description = text.replacingOccurrences(of: " | ", with: ". ")
            }
        }
    }
}
