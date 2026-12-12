import ConceptCore
import CoreGraphics
import CryptoKit
import Foundation
import ShotsMedia

/// Reuses entries from the last project build with the same pinned serverless encoder.
enum IncrementalRefPackBuild {
    typealias Output = (file: RunFile, data: Data)

    private struct SourceKey: Hashable {
        let kind: RefPackMediaKind
        let sha256: String

        init(_ source: ReferenceAssetReceiptSource) {
            kind = source.kind
            sha256 = source.sha256
        }

        init(kind: RefPackMediaKind, sha256: String) {
            self.kind = kind
            self.sha256 = sha256
        }
    }

    private struct Entry {
        var source: ReferenceAssetReceiptSource
        let metadata: JSONObject
        let tensors: [String: SafetensorsTensor]
        let encoderClass: String
    }

    /// The worker's existing input/output contract also builds any subset of the sources.
    @MainActor static func build(
        _ prepared: ServerlessReferenceMediaPrep.PreparedPayload,
        in project: URL,
        image: String,
        encode: ([StagedReferenceInput], ReferenceAssetManifest) async throws -> [Output]
    ) async throws -> [Output] {
        let manifest = prepared.manifest
        let previous = ProjectReferenceLibrary.records(in: project).first { $0.slug == manifest.slug }
        let pinned = image.range(of: #"@sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil
        guard pinned, let previous, let receipt = ProjectReferenceLibrary.buildReceipt(for: previous),
              receipt.serverlessWorkerImage == image, !receipt.vaeSourceRevision.isEmpty,
              prepared.files.count == manifest.sources.count,
              let cached = try? entries(in: receipt, read: { path in
                  guard let url = ReferenceAssetPaths.confinedURL(relativePath: path, in: previous.buildDirectory)
                  else { throw invalidEntries }
                  return try Data(contentsOf: url, options: .mappedIfSafe)
              })
        else {
            return try await stamp(encode(prepared.files, manifest), image: pinned ? image : nil)
        }

        var current: [Entry?] = try zip(prepared.files, manifest.sources).map { file, source in
            try Task.checkCancellation()
            let settingsMatch = source.kind == .audio || (
                receipt.referenceMegapixels == manifest.referenceMegapixels
                    && (source.kind != .video || receipt.videoFramePolicy == manifest.videoFramePolicy)
            )
            guard settingsMatch else { return nil }
            let key = try SourceKey(kind: source.kind, sha256: RunArtifacts.sha256(of: file.source))
            return cached.first { SourceKey($0.source) == key }
        }
        let missing = current.indices.filter { current[$0] == nil }
        if missing.count == current.count {
            return try await stamp(encode(prepared.files, manifest), image: image)
        }

        var combined = receipt
        var audioPreview: Data?
        if !missing.isEmpty {
            var partial = manifest
            partial.sources = missing.map { manifest.sources[$0] }
            // Image and motion roles require visual media on the worker, even when only voice changed.
            if partial.sources.allSatisfy({ $0.kind == .audio }) {
                partial.role = .audio
                partial.conceptType = RefPackRole.audio.refModConceptType
            }
            let built = try await encode(missing.map { prepared.files[$0] }, partial)
            let encoded = try readReceipt(built)
            guard encoded.vaeSourceRepo == receipt.vaeSourceRepo,
                  encoded.vaeSourceRevision == receipt.vaeSourceRevision else {
                throw StudioError.message("The RefPack worker changed encoders during the rebuild. Build again.")
            }
            let fresh = try entries(in: encoded, read: { try read($0, from: built) })
            guard fresh.map(\.source.filename) == partial.sources.map(\.filename) else { throw invalidEntries }
            for (index, entry) in zip(missing, fresh) {
                current[index] = entry
            }
            combined.videoVAEFile = encoded.videoVAEFile ?? receipt.videoVAEFile
            combined.audioVAEFile = encoded.audioVAEFile ?? receipt.audioVAEFile
            audioPreview = encoded.previewPath.flatMap { path in built.first { $0.file.path == path }?.data }
        } else if receipt.sources.allSatisfy({ $0.kind == .audio }), let url = previous.previewURL {
            audioPreview = try? Data(contentsOf: url)
        }
        try Task.checkCancellation()
        let ordered = try zip(current, manifest.sources).map { entry, source -> Entry in
            guard var entry else { throw invalidEntries }
            entry.source.filename = source.filename
            entry.source.originalName = source.originalName ?? source.filename
            return entry
        }
        return try outputs(ordered, manifest: manifest, receipt: combined, audioPreview: audioPreview)
    }

    private static var invalidEntries: StudioError {
        .message("The RefPack's sources and encoded entries do not match its build receipt.")
    }

    private static func read(_ path: String, from built: [Output]) throws -> Data {
        guard let data = built.first(where: { $0.file.path == path })?.data else { throw invalidEntries }
        return data
    }

    private static func readReceipt(_ built: [Output]) throws -> ReferenceAssetReceipt {
        try JSONDecoder().decode(ReferenceAssetReceipt.self, from: read("receipt.json", from: built))
    }

    private static func stamp(_ built: [Output], image: String?) throws -> [Output] {
        guard let image else { return built }
        var receipt = try readReceipt(built)
        receipt.serverlessWorkerImage = image
        return try built.filter { $0.file.path != "receipt.json" } + [receiptOutput(receipt)]
    }

    private static func entries(in receipt: ReferenceAssetReceipt, read: (String) throws -> Data) throws -> [Entry] {
        var byFilename: [String: Entry] = [:]
        for artifact in receipt.artifacts {
            let audio = artifact.kind == ReferenceAssetArtifact.kindRefPackAudio
            guard audio || artifact.kind == ReferenceAssetArtifact.kindRefPackVisual else { throw invalidEntries }
            let sources = receipt.sources.filter { ($0.kind == .audio) == audio }
            let bytes = try read(artifact.path)
            guard bytes.count == artifact.sizeBytes, sha256(bytes) == artifact.sha256 else { throw invalidEntries }
            let file = try SafetensorsFile.read(from: bytes)
            let metadataKey = ReferenceAssetSafetensors.refPackMetaKey
            guard let raw = file.metadata[metadataKey],
                  let header = try JSONValue(parsing: raw).objectValue,
                  header["format"]?.stringValue == ReferenceAssetSafetensors.refPackFormat,
                  header["version"]?.intValue == ReferenceAssetSafetensors.refPackVersion,
                  let encoder = header["encoder_class"]?.stringValue,
                  let entries = header["entries"]?.arrayValue, entries.count == sources.count
            else { throw invalidEntries }
            let shapes = file.tensors.mapValues(\.shape)
            for (source, record) in zip(sources, entries) {
                guard let metadata = record.objectValue, metadata["kind"]?.stringValue == source.kind.rawValue,
                      byFilename[source.filename] == nil, !source.sha256.isEmpty else { throw invalidEntries }
                try ReferenceAssetSafetensors.validateEntryTensors(
                    metadata, kind: source.kind, tensorShapes: shapes, fileName: artifact.path
                )
                var tensors: [String: SafetensorsTensor] = [:]
                for field in ReferenceAssetSafetensors.tensorFields {
                    guard let key = metadata["\(field)_key"]?.stringValue else { continue }
                    guard let tensor = file.tensors[key] else { throw invalidEntries }
                    tensors[field] = tensor
                }
                byFilename[source.filename] = Entry(
                    source: source, metadata: metadata, tensors: tensors, encoderClass: encoder
                )
            }
        }
        return try receipt.sources.map {
            guard let entry = byFilename[$0.filename] else { throw invalidEntries }
            return entry
        }
    }

    private static func outputs(
        _ entries: [Entry], manifest: ReferenceAssetManifest, receipt original: ReferenceAssetReceipt,
        audioPreview: Data?
    ) throws -> [Output] {
        var receipt = original
        receipt.name = manifest.name
        receipt.trigger = manifest.trigger
        receipt.role = manifest.role
        receipt.conceptType = manifest.conceptType
        receipt.description = manifest.description
        receipt.referenceMegapixels = manifest.referenceMegapixels
        receipt.videoFramePolicy = manifest.videoFramePolicy
        receipt.sources = entries.map(\.source)
        receipt.artifacts = []
        receipt.createdAt = ISO8601DateFormatter().string(from: Date())
        let visual = entries.filter { $0.source.kind != .audio }
        let audio = entries.filter { $0.source.kind == .audio }
        if visual.isEmpty { receipt.videoVAEFile = nil }
        if audio.isEmpty { receipt.audioVAEFile = nil }
        var built: [Output] = []
        for (group, name, kind) in [
            (visual, manifest.slug, ReferenceAssetArtifact.kindRefPackVisual),
            (audio, manifest.slug + "-audio", ReferenceAssetArtifact.kindRefPackAudio),
        ] where !group.isEmpty {
            let (file, artifact) = try pack(group, name: name, kind: kind)
            built.append(file)
            receipt.artifacts.append(artifact)
        }
        receipt.visualTokensRefpack = visual.reduce(0) { $0 + $1.source.tokensRefpack }
        receipt.audioTokens = audio.reduce(0) { $0 + $1.source.tokensRefpack }
        let tokens = receipt.visualTokensRefpack + receipt.audioTokens
        // RefPack-only builds have one worker warning, based on the combined pack size.
        let warning = H3ReferenceBudget.shared.refpackHeavyTokenWarning
        receipt.warnings = tokens > warning ? [
            "RefPack total (\(tokens) tokens) exceeds \(warning); watch DiT attention VRAM.",
        ] : []
        let tiles = visual.prefix(4).compactMap { entry -> (image: CGImage, label: String)? in
            guard let tensor = entry.tensors["vision"], let image = firstFrame(tensor) else { return nil }
            return (image, entry.source.originalName ?? entry.source.filename)
        }
        receipt.previewPath = nil
        if !tiles.isEmpty {
            let jpeg = try NumberedContactSheet.jpeg(tiles, columns: min(2, tiles.count))
            receipt.previewPath = "preview.jpg"
            built.append(output("preview.jpg", jpeg))
        } else if visual.isEmpty, let audioPreview {
            receipt.previewPath = "preview.png"
            built.append(output("preview.png", audioPreview))
        }
        try built.append(receiptOutput(receipt))
        return built
    }

    private static func pack(_ group: [Entry], name: String, kind: String) throws -> (Output, ReferenceAssetArtifact) {
        guard let encoder = group.first?.encoderClass, group.allSatisfy({ $0.encoderClass == encoder })
        else { throw invalidEntries }
        var file = SafetensorsFile()
        let entries = group.enumerated().map { index, entry -> JSONValue in
            var record = entry.metadata
            for (field, tensor) in entry.tensors {
                let key = "references.\(index).\(field)"
                file.tensors[key] = tensor
                record["\(field)_key"] = .string(key)
            }
            return .object(record)
        }
        let kinds = group.map(\.source.kind)
        let target = kinds.allSatisfy { $0 == .image } ? "h3" : "h3_video"
        let format = ReferenceAssetSafetensors.refPackFormat
        let version = ReferenceAssetSafetensors.refPackVersion
        let header: JSONObject = [
            "format": .string(format), "version": .int(version), "name": .string(name),
            "target": .string(target), "source_target": .string("h3_video"), "encoder_class": .string(encoder),
            "entries": .array(entries),
        ]
        file.metadata[ReferenceAssetSafetensors.refPackMetaKey] = JSONValue.object(header).pythonDumps()
        let built = try output("refpack/\(name).safetensors", file.serialized())
        return (built, ReferenceAssetArtifact(
            kind: kind, path: built.file.path, format: format, formatVersion: version, target: target,
            entryCount: group.count, entryKinds: kinds, tokens: group.reduce(0) { $0 + $1.source.tokensRefpack },
            sizeBytes: built.file.size, sha256: built.file.sha256
        ))
    }

    /// The worker stores normalized RGB frames as float32. Use its first vision frame for the preview.
    private static func firstFrame(_ tensor: SafetensorsTensor) -> CGImage? {
        guard tensor.dtype == "F32", tensor.shape.count == 4, tensor.shape[0] > 0,
              tensor.shape[1] > 0, tensor.shape[2] > 0, tensor.shape[3] == 3 else { return nil }
        let height = tensor.shape[1]
        let width = tensor.shape[2]
        var pixels = Data(repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBytes { (rgba: UnsafeMutableRawBufferPointer) in
            tensor.data.withUnsafeBytes { rgb in
                for index in 0 ..< width * height {
                    for channel in 0 ..< 3 {
                        let offset = (index * 3 + channel) * MemoryLayout<Float>.size
                        let value = rgb.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        rgba[index * 4 + channel] = value.isFinite
                            ? UInt8((min(1, max(0, value)) * 255).rounded()) : 0
                    }
                }
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func output(_ path: String, _ data: Data) -> Output {
        (RunFile(path: path, size: data.count, sha256: sha256(data)), data)
    }

    private static func receiptOutput(_ receipt: ReferenceAssetReceipt) throws -> Output {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try output("receipt.json", encoder.encode(receipt))
    }
}
