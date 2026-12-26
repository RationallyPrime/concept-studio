import ConceptCore
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import Yams

struct HubArtifactImport: Sendable {
    enum Kind: String, CaseIterable, Identifiable {
        case adapter = "Adapter"
        case refPack = "RefPack"

        var id: Self {
            self
        }
    }

    struct Catalog: Sendable {
        let location: HubArtifactLocation
        let commit: String
        let files: [HubFile]

        func choices(for kind: Kind) -> [String] {
            files.map(\.path).filter { path in
                if let file = location.file, path != file { return false }
                if !location.folder.isEmpty, !path.hasPrefix(location.folder + "/") { return false }
                return path.hasSuffix(".safetensors")
                    || (kind == .refPack && (path as NSString).lastPathComponent == "receipt.json")
            }.sorted()
        }

        func nearby(_ name: String, for path: String) -> HubFile? {
            let folder = (path as NSString).deletingLastPathComponent
            let local = folder.isEmpty ? name : "\(folder)/\(name)"
            return files.first { $0.path == local } ?? files.first { $0.path == name }
        }
    }

    struct File: Sendable {
        let url: URL
        let origin: HubArtifactOrigin
        let bytes: Int
    }

    struct PackPart: Sendable {
        let file: File
        let kind: ShotsMedia.ReferenceAssetArtifact.Kind
    }

    struct Pack: Sendable {
        let parts: [PackPart]
        let role: ReferenceAssetRole
        let description: String
    }

    enum Payload: Sendable {
        case adapter(File, HubAdapterVariant?, trigger: String)
        case refPack(Pack)
    }

    let folder: URL
    let name: String
    let payload: Payload
    var adapterModel: ShotRenderModel?

    static func catalog(_ input: String, client: HubClient) async throws -> Catalog {
        let location = try HubArtifactLocation(input)
        let commit = try await client.revisionSHA(repo: location.repo, revision: location.revision, kind: location.kind)
        let files = try await client.listFiles(repo: location.repo, revision: commit, kind: location.kind)
        return Catalog(
            location: location,
            commit: commit,
            files: files.filter { HubArtifactLocation.validPath($0.path) }
        )
    }

    static func prepare(
        path: String, kind: Kind, catalog: Catalog, client: HubClient
    ) async throws -> Self {
        guard catalog.choices(for: kind).contains(path),
              let selected = catalog.files.first(where: { $0.path == path }) else {
            throw StudioError.message("Choose a file from this Hugging Face revision.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hub-import-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            let request = Download(catalog: catalog, client: client, folder: folder)
            let result = if kind == .adapter {
                try await request.adapter(selected)
            } else {
                try await request.refPack(selected)
            }
            try Task.checkCancellation()
            return result
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func removeTemporaryFiles() {
        try? FileManager.default.removeItem(at: folder)
    }
}

private extension HubArtifactImport {
    struct Download {
        let catalog: Catalog
        let client: HubClient
        let folder: URL

        func fetch(_ remote: HubFile) async throws -> File {
            let url = folder.appendingPathComponent(UUID().uuidString + ".safetensors")
            let loc = catalog.location
            try await client.download(
                repo: loc.repo,
                path: remote.path,
                revision: catalog.commit,
                kind: loc.kind,
                to: url
            )
            try Task.checkCancellation()
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let sha256 = try RunArtifacts.sha256(of: url)
            guard bytes > 0, remote.size == 0 || remote.size == bytes,
                  !remote.isLFS || remote.oid.lowercased() == sha256 else {
                throw StudioError.message("The downloaded file differs from the Hugging Face revision.")
            }
            return File(url: url, origin: .init(
                kind: loc.kind, repo: loc.repo.id, commit: catalog.commit, path: remote.path, sha256: sha256
            ), bytes: bytes)
        }

        func smallFile(_ file: HubFile) async throws -> Data {
            let loc = catalog.location
            guard (1 ... 1_048_576).contains(file.size) else {
                throw StudioError.message("The Hub metadata file is empty or exceeds 1 MiB.")
            }
            return try await client.download(repo: loc.repo, path: file.path, revision: catalog.commit, kind: loc.kind)
        }

        func adapter(_ selected: HubFile) async throws -> HubArtifactImport {
            let file = try await fetch(selected)
            var values: [JSONValue] = []
            for name in ["run.json", "adapter_config.json", "native-config.json", "config.yaml", "README.md"] {
                if let entry = catalog.nearby(name, for: selected.path), (1 ... 1_048_576).contains(entry.size) {
                    let data = try await smallFile(entry)
                    if let value = Self.metadata(data, name: name) { values.append(value) }
                }
            }
            let inspection = try HubImportedAdapter.inspectAdapter(
                file.url,
                metadata: values,
                sourceRepo: catalog.location.repo.id,
                sourcePath: selected.path
            )
            let trigger = HubImportedAdapter.suggestedTrigger(file: file.url, metadata: values)
            let name = ((selected.path as NSString).lastPathComponent as NSString).deletingPathExtension
            return .init(
                folder: folder,
                name: name,
                payload: .adapter(file, inspection.variant, trigger: trigger),
                adapterModel: inspection.model
            )
        }

        static func metadata(_ data: Data, name: String) -> JSONValue? {
            if name.hasSuffix(".json") { return try? JSONValue(parsing: data) }
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            if name == "README.md" {
                let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                var fields = JSONObject()
                if normalized.hasPrefix("---\n") {
                    let body = normalized.dropFirst(4)
                    if let end = body.range(of: "\n---"),
                       let card = try? YAMLDecoder().decode(JSONObject.self, from: String(body[..<end.lowerBound])) {
                        fields = card
                    }
                }
                let trainingLines = normalized.split(separator: "\n").map(String.init).filter { line in
                    let words = line.lowercased()
                    return ["trained on", "trained against", "training base", "base model:"].contains {
                        words.contains($0)
                    }
                }
                fields["target_model"] = .array(trainingLines.map(JSONValue.string))
                return .object(fields)
            }
            return try? YAMLDecoder().decode(JSONValue.self, from: text)
        }

        func refPack(_ selected: HubFile) async throws -> HubArtifactImport {
            if (selected.path as NSString).lastPathComponent == "receipt.json" {
                let receipt = try await JSONDecoder().decode(
                    ShotsMedia.ReferenceAssetReceipt.self, from: smallFile(selected)
                )
                let parts = try await receiptParts(receipt, path: selected.path)
                let embedded = try parts.compactMap { try Self.description(in: manifest(for: $0.file)) }
                let description = embedded.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    ?? receipt.description
                return .init(folder: folder, name: receipt.name, payload: .refPack(.init(
                    parts: parts, role: receipt.role, description: description
                )))
            }
            let file = try await fetch(selected)
            let info = try manifest(for: file)
            let entries = info["entries"]?.arrayValue ?? []
            let kinds = Set(entries.compactMap { $0.objectValue?["kind"]?.stringValue })
            let role: ReferenceAssetRole = switch kinds {
            case ["audio"]: .audio
            case ["video"]: .motion
            default: info["role"]?.stringValue.flatMap(ReferenceAssetRole.init(rawValue:)) ?? .reference
            }
            let part = PackPart(file: file, kind: role == .audio ? .refpackAudio : .refpackVisual)
            let name = info["name"]?.stringValue ?? (selected.path as NSString).lastPathComponent
            return .init(folder: folder, name: name, payload: .refPack(.init(
                parts: [part], role: role, description: Self.description(in: info) ?? ""
            )))
        }

        static func description(in info: JSONObject) -> String? {
            info["groups"]?.arrayValue?.compactMap { $0.objectValue?["description"]?.stringValue }.first
                ?? info["description"]?.stringValue
        }

        func receiptParts(_ receipt: ShotsMedia.ReferenceAssetReceipt, path: String) async throws -> [PackPart] {
            guard receipt.schemaVersion == ShotsMedia.ReferenceAssetReceipt.supportedSchemaVersion,
                  receipt.modelFamily == "minimax-h3" else {
                throw StudioError.message("Choose a MiniMax H3 RefPack build receipt.")
            }
            let artifacts = receipt.artifacts.filter { $0.kind == .refpackVisual || $0.kind == .refpackAudio }
            guard !artifacts.isEmpty, Set(artifacts.map(\.kind)).count == artifacts.count else {
                throw StudioError.message("The receipt must identify one visual or audio RefPack, or both.")
            }
            let parent = (path as NSString).deletingLastPathComponent
            var parts: [PackPart] = []
            for artifact in artifacts {
                let remotePath = parent.isEmpty ? artifact.path : "\(parent)/\(artifact.path)"
                guard HubArtifactLocation.validPath(artifact.path),
                      let remote = catalog.files.first(where: { $0.path == remotePath }) else {
                    throw StudioError.message("The RefPack receipt names a missing artifact.")
                }
                let file = try await fetch(remote)
                guard artifact.sha256.isEmpty || artifact.sha256.lowercased() == file.origin.sha256,
                      artifact.sizeBytes == 0 || artifact.sizeBytes == file.bytes else {
                    throw StudioError.message("A RefPack file differs from its source receipt.")
                }
                parts.append(.init(file: file, kind: artifact.kind))
            }
            return parts
        }

        func manifest(for file: File) throws -> JSONObject {
            let header = try SafetensorsHeader.read(at: file.url)
            guard let raw = header.metadata[ReferenceAssetSafetensors.refPackMetaKey],
                  let object = try JSONValue(parsing: raw).objectValue,
                  object["format"]?.stringValue == ReferenceAssetSafetensors.refPackFormat,
                  object["version"]?.intValue == ReferenceAssetSafetensors.refPackVersion,
                  let target = object["target"]?.stringValue, ["h3", "h3_image", "h3_video"].contains(target) else {
                throw StudioError.message("Choose a standalone BExplains H3 RefPack v1 or its build receipt.")
            }
            return object
        }
    }
}

extension ProductionProject {
    mutating func importHubArtifact(
        _ prepared: HubArtifactImport,
        into assetID: UUID?,
        name: String,
        role: ReferenceAssetRole,
        variant: HubAdapterVariant?,
        trigger: String,
        useSuggestedDescription: Bool
    ) throws -> ProductionAsset {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var asset: ProductionAsset
        if let assetID {
            guard let selected = assets.first(where: { $0.id == assetID }) else {
                throw StudioError.message("The selected Cast & World asset is no longer in this project.")
            }
            asset = selected
        } else {
            guard !title.isEmpty else { throw StudioError.message("Enter a name for the new asset.") }
            asset = newAsset(name: title, role: role)
        }
        let created: URL?
        switch prepared.payload {
        case let .adapter(file, detectedVariant, _):
            guard let variant else {
                let message = prepared.adapterModel == .ltx25
                    ? "Confirm this adapter was trained for LTX-2.5 identity."
                    : "Choose the video variant this adapter was trained for."
                throw StudioError.message(message)
            }
            guard prepared.adapterModel == nil || variant.renderModel == prepared.adapterModel else {
                throw StudioError.message("The selected target model conflicts with the adapter weights.")
            }
            guard detectedVariant == nil || detectedVariant == variant else {
                throw StudioError.message("The selected video variant conflicts with the adapter metadata.")
            }
            if let existing = asset.hubAdapters.first(where: { $0.source == file.origin }) {
                try existing.install(file.url, into: directory, restoring: true)
                return asset
            }
            let adapter = HubImportedAdapter(id: UUID(), source: file.origin, variant: variant, trigger: trigger)
            try adapter.install(file.url, into: directory)
            asset.importedAdapters = asset.hubAdapters + [adapter]
            created = adapter.folder(in: directory)
        case let .refPack(pack):
            let text = pack.description.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty, asset.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || useSuggestedDescription { asset.description = text }
            created = try installHubRefPack(pack, for: asset, stagingRoot: prepared.folder)
        }
        do {
            try Task.checkCancellation()
            let latest = try ProductionProject.open(at: directory)
            guard latest.id == id,
                  latest.assets.first(where: { $0.id == asset.id }) == assets.first(where: { $0.id == asset.id })
            else { throw StudioError.message("The destination asset changed while importing. Try again.") }
            var updated = latest
            try updated.storeAsset(asset)
            self = updated
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw error
        }
        return asset
    }

    private func installHubRefPack(
        _ pack: HubArtifactImport.Pack, for asset: ProductionAsset, stagingRoot: URL
    ) throws -> URL? {
        let entries = pack.parts.map { part in
            SceneBundleEntryInput(fileURL: part.file.url, role: part.kind == .refpackAudio ? .audio : asset.role)
        }
        let hasVisual = pack.parts.contains { $0.kind == .refpackVisual }
        guard (hasVisual && asset.role != .audio) || (!hasVisual && asset.role == .audio) else {
            throw StudioError
                .message("Choose an Audio asset for an audio-only RefPack, or a visual role for a visual pack.")
        }
        let sources = pack.parts.map(\.file.origin).sorted { $0.path < $1.path }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let sourceBytes = try encoder.encode(sources)
        let id = "hub-" + SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined()
        if let existing = refPackBuilds(slug: asset.slug).first(where: { $0.buildDirectory.lastPathComponent == id }) {
            try validateExistingImport(existing, pack: pack)
            return nil
        }
        let folder = stagingRoot.appendingPathComponent(id)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        var visualTokens = 0
        var audioTokens = 0
        var artifacts: [ShotsMedia.ReferenceAssetArtifact] = []
        for (part, entry) in zip(pack.parts, entries) {
            let map = try ReferenceAssetSafetensors.previewSceneMap(entries: [entry], bundleName: asset.name)
            let kinds = map.groups.flatMap(\.entryKinds)
            let audioOnly = kinds.allSatisfy { $0 == .audio }
            guard audioOnly == (part.kind == .refpackAudio) else {
                throw StudioError.message("The RefPack media does not match the artifact type.")
            }
            visualTokens += map.visualTokens
            audioTokens += map.audioTokens
            let name = audioOnly ? "audio.safetensors" : "visual.safetensors"
            try manager.copyItem(at: part.file.url, to: folder.appendingPathComponent(name))
            artifacts.append(.init(
                kind: part.kind, path: name, format: ReferenceAssetSafetensors.refPackFormat,
                formatVersion: ReferenceAssetSafetensors.refPackVersion, target: map.target,
                entryCount: kinds.count, entryKinds: kinds, tokens: map.totalTokens,
                sizeBytes: part.file.bytes, sha256: part.file.origin.sha256
            ))
        }
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: asset.slug, name: asset.name, role: asset.role, visualTokensRefPack: visualTokens,
            audioTokens: audioTokens, artifacts: artifacts,
            createdAt: ISO8601DateFormatter().string(from: Date()), hubSources: sources
        )
        try AtomicFile.write(encoder.encode(receipt), to: folder.appendingPathComponent("receipt.json"))
        try ProjectReferenceLibrary.importBuild(
            .init(receipt: receipt, buildDirectory: folder), from: stagingRoot, as: asset.slug, into: directory,
            asAdditionalBuild: true
        )
        return try ProjectReferenceLibrary.writableRoot(in: directory)
            .appendingPathComponent(asset.slug).appendingPathComponent(id)
    }

    private func validateExistingImport(_ existing: ReferenceAssetRecord, pack: HubArtifactImport.Pack) throws {
        for part in pack.parts {
            guard let local = existing.artifactURL(for: part.kind),
                  try RunArtifacts.sha256(of: local) == part.file.origin.sha256 else {
                throw StudioError.message("Restore the original bytes for this imported RefPack.")
            }
        }
    }
}

extension HubArtifactImport {
    /// The adapter this import stands for, which an earlier import of the same file may have added.
    func adapter(in asset: ProductionAsset) -> HubImportedAdapter? {
        guard case let .adapter(file, _, _) = payload else { return nil }
        return asset.hubAdapters.first { $0.source == file.origin }
    }
}
