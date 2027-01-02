import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import CryptoKit
import Foundation
@testable import ShotsMedia
import Testing

@MainActor struct IncrementalRefPackBuildTests {
    private let image = "worker@sha256:" + String(repeating: "a", count: 64)

    @Test func replacingOneOfSixPicturesUploadsOnlyThatPictureAndPreservesFiveEntries() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await payload([1, 2, 3, 4, 5, 6], in: root)
        let gpu = makeIsolatedWorkspace()
        let initial = try await IncrementalRefPackBuild.build(original, in: root, image: image, encode: worker)
        let first = try gpu.publishServerlessReferenceBuild(
            initial, runID: "first", slug: original.manifest.slug, projectDirectory: root
        )
        let replacement = try await payload([1, 2, 7, 4, 5, 6], in: root)
        let rebuilt = try await IncrementalRefPackBuild.build(replacement, in: root, image: image) { files, manifest in
            #expect(files.map(\.stagedName) == ["s0003.png"])
            let input = try GPUWorkspace.serverlessJobInput(files: files, manifest: manifest)
            #expect(input["files"]?.objectValue?.pairs.map(\.key) == ["s0003.png"])
            return try worker(files, manifest)
        }
        let second = try gpu.publishServerlessReferenceBuild(
            rebuilt, runID: "second", slug: replacement.manifest.slug, projectDirectory: root
        )
        let before = try visualPack(first)
        let after = try visualPack(second)
        for index in 0 ..< 6 {
            for field in ["latent", "vision"] {
                let key = "references.\(index).\(field)"
                if index == 2 {
                    #expect(before.tensors[key] != after.tensors[key])
                } else {
                    #expect(before.tensors[key] == after.tensors[key])
                }
            }
        }
        #expect(second.receipt.visualTokensRefPack == 6)
        #expect(second.receipt.sources.map(\.filename) == replacement.manifest.sources.map(\.filename))
        #expect(second.receipt.previewPath == "preview.jpg")
        #expect(second.receipt.serverlessWorkerImage == image)
    }

    @Test func removalAndReorderingReuseThePackLocally() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await payload([1, 2, 3], in: root)
        let gpu = makeIsolatedWorkspace()
        let initial = try await IncrementalRefPackBuild.build(original, in: root, image: image, encode: worker)
        let first = try gpu.publishServerlessReferenceBuild(
            initial, runID: "first", slug: original.manifest.slug, projectDirectory: root
        )
        let reordered = try await payload([3, 1], in: root)
        let rebuilt = try await IncrementalRefPackBuild.build(reordered, in: root, image: image) { _, _ in
            Issue.record("A media-only reorder or removal must not submit a serverless job.")
            throw CancellationError()
        }
        let second = try gpu.publishServerlessReferenceBuild(
            rebuilt, runID: "second", slug: reordered.manifest.slug, projectDirectory: root
        )
        let before = try visualPack(first)
        let after = try visualPack(second)
        #expect(after.tensors.count == 4)
        #expect(after.tensors["references.0.latent"] == before.tensors["references.2.latent"])
        #expect(after.tensors["references.1.vision"] == before.tensors["references.0.vision"])
        #expect(second.receipt.sources.map(\.originalName) == reordered.manifest.sources.map(\.originalName))
        #expect(second.receipt.visualTokensRefPack == 2)
    }

    @Test func changingEncoderOrResolutionOrLosingPriorIntegrityEncodesTheWholeSet() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await payload([1, 2], in: root)
        let gpu = makeIsolatedWorkspace()
        let initial = try await IncrementalRefPackBuild.build(original, in: root, image: image, encode: worker)
        let first = try gpu.publishServerlessReferenceBuild(
            initial, runID: "first", slug: original.manifest.slug, projectDirectory: root
        )
        let changed = try await payload([1, 2], in: root, megapixels: 0.4)
        let otherImage = "worker@sha256:" + String(repeating: "b", count: 64)
        for (input, workerImage) in [(original, otherImage), (changed, image)] {
            _ = try await IncrementalRefPackBuild.build(input, in: root, image: workerImage) { files, manifest in
                #expect(files.count == 2)
                return try worker(files, manifest)
            }
        }
        try Data("damaged".utf8).write(to: first.outputDirectory.appendingPathComponent("refpack/violet.safetensors"))
        _ = try await IncrementalRefPackBuild.build(original, in: root, image: image) { files, manifest in
            #expect(files.count == 2)
            return try worker(files, manifest)
        }
    }

    @Test func addingVoiceUsesAnAudioOnlyWorkerJobAndKeepsTheVisualPack() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await payload([1, 2], in: root)
        let gpu = makeIsolatedWorkspace()
        let initial = try await IncrementalRefPackBuild.build(original, in: root, image: image, encode: worker)
        let first = try gpu.publishServerlessReferenceBuild(
            initial, runID: "first", slug: original.manifest.slug, projectDirectory: root
        )
        let voice = root.appendingPathComponent("voice.wav")
        let voiceBytes = Data("prepared voice fixture".utf8)
        try voiceBytes.write(to: voice)
        var manifest = original.manifest
        manifest.sources.append(.init(filename: "a0001.wav", kind: .audio, originalName: "Voice"))
        let withVoice = ServerlessReferenceMediaPrep.PreparedPayload(
            files: original.files + [
                .init(source: voice, stagedName: "a0001.wav", sampleID: "Voice", isAudio: true),
            ],
            manifest: manifest, workingDirectory: nil
        )
        let rebuilt = try await IncrementalRefPackBuild.build(withVoice, in: root, image: image) { files, partial in
            #expect(files.map(\.stagedName) == ["a0001.wav"])
            #expect(partial.role == .audio)
            #expect(partial.conceptType == "voice")
            return try audioWorker(partial, voiceBytes)
        }
        let second = try gpu.publishServerlessReferenceBuild(
            rebuilt, runID: "second", slug: original.manifest.slug, projectDirectory: root
        )
        #expect(try visualPack(second).tensors == visualPack(first).tensors)
        #expect(second.receipt.role == .character)
        #expect(second.receipt.audioTokens == 8)
        #expect(second.receipt.audioVAEFile == "audio.safetensors")
        #expect(second.receipt.sources.map(\.kind) == [.image, .image, .audio])
    }

    private func audioWorker(
        _ manifest: ReferenceAssetManifest, _ source: Data
    ) throws -> [IncrementalRefPackBuild.Output] {
        let path = "refpack/violet-audio.safetensors"
        let key = "references.0.audio_latent"
        let header: JSONObject = [
            "format": .string("bexplains.refpack"), "version": .int(1), "name": .string("violet-audio"),
            "target": .string("h3_video"), "source_target": .string("h3_video"),
            "encoder_class": .string("FixtureAudioVAE"),
            "entries": .array([.object(["kind": .string("audio"), "audio_latent_key": .string(key)])]),
        ]
        let packed = try SafetensorsFile(
            metadata: ["bexplains_refpack": JSONValue.object(header).pythonDumps()],
            tensors: [key: .init(dtype: "F32", shape: [1, 32, 2, 4], data: Data(count: 1 * 32 * 2 * 4 * 4))]
        ).serialized()
        let receipt = ReferenceAssetReceipt(
            slug: manifest.slug, name: manifest.name, role: manifest.role, conceptType: manifest.conceptType,
            vaeSourceRevision: "fixture-revision", audioVAEFile: "audio.safetensors", audioTokens: 8,
            previewPath: nil, sources: [
                .init(
                    filename: "a0001.wav",
                    originalName: "Voice",
                    kind: .audio,
                    sha256: digest(source),
                    tokensRefpack: 8
                ),
            ],
            artifacts: [.init(
                kind: ReferenceAssetArtifact.Kind.refpackAudio, path: path, format: "bexplains.refpack",
                target: "h3_video", entryCount: 1, entryKinds: [.audio], tokens: 8,
                sizeBytes: packed.count, sha256: digest(packed)
            )]
        )
        return try [(path, packed), ("receipt.json", JSONEncoder().encode(receipt))].map { path, data in
            (RunFile(path: path, size: data.count, sha256: digest(data)), data)
        }
    }

    private func payload(
        _ colors: [UInt8], in project: URL, megapixels: Double = 0.7
    ) async throws -> ServerlessReferenceMediaPrep.PreparedPayload {
        let directory = project.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let inputs = try colors.map { color in
            let url = directory.appendingPathComponent("\(color).png")
            try photo(color).write(to: url)
            return ReferenceAssetBuildInput(sampleID: "\(color)", fileURL: url, kind: .image)
        }
        let config = ConceptReferenceConfig(role: .character, referenceMegapixels: megapixels)
        let request = ReferenceAssetBuildRequest(
            slug: "violet", name: "Violet", config: config, visualInputs: inputs, audioInput: nil
        )
        let (files, manifest) = GPUWorkspace.stagedReferenceInputs(request)
        return try await ServerlessReferenceMediaPrep.prepare(files: files, manifest: manifest)
    }

    private func photo(_ shade: UInt8) throws -> Data {
        let space = CGColorSpaceCreateDeviceRGB()
        let canvas = try #require(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        canvas.setFillColor(red: CGFloat(shade) / 255, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        return try MediaEditor.png(#require(canvas.makeImage()))
    }

    private func worker(
        _ files: [StagedReferenceInput], _ manifest: ReferenceAssetManifest
    ) throws -> [IncrementalRefPackBuild.Output] {
        var pack = SafetensorsFile()
        var sources: [ReferenceAssetReceiptSource] = []
        let entries = try zip(files, manifest.sources).enumerated().map { index, pair -> JSONValue in
            let (file, source) = pair
            let bytes = try Data(contentsOf: file.source)
            let sourceDigest = digest(bytes)
            sources.append(.init(
                filename: source.filename, originalName: source.originalName, kind: .image, sha256: sourceDigest,
                tokensRefpack: 1
            ))
            let stem = "references.\(index)"
            pack.tensors[stem + ".latent"] = SafetensorsTensor(
                dtype: "U8", shape: [1, 24, 1, 2, 2], data: Data(repeating: UInt8(file.sampleID)!, count: 96)
            )
            pack.tensors[stem + ".vision"] = SafetensorsTensor(
                dtype: "F32", shape: [1, 8, 8, 3], data: Data(repeating: UInt8(file.sampleID)!, count: 8 * 8 * 3 * 4)
            )
            return .object([
                "kind": .string("image"), "latent_key": .string(stem + ".latent"),
                "vision_key": .string(stem + ".vision"),
            ])
        }
        let header: JSONObject = [
            "format": .string("bexplains.refpack"), "version": .int(1), "name": .string(manifest.slug),
            "target": .string("h3"), "source_target": .string("h3_video"), "encoder_class": .string("FixtureVAE"),
            "entries": .array(entries),
        ]
        pack.metadata["bexplains_refpack"] = JSONValue.object(header).pythonDumps()
        let packed = try pack.serialized()
        let relative = "refpack/\(manifest.slug).safetensors"
        let receipt = ReferenceAssetReceipt(
            slug: manifest.slug, name: manifest.name, role: manifest.role, conceptType: manifest.conceptType,
            vaeSourceRevision: "fixture-revision", referenceMegapixels: manifest.referenceMegapixels,
            videoFramePolicy: manifest.videoFramePolicy, visualTokensRefPack: sources.count, previewPath: nil,
            sources: sources,
            artifacts: [.init(
                kind: ReferenceAssetArtifact.Kind.refpackVisual, path: relative, format: "bexplains.refpack",
                entryCount: sources.count, entryKinds: sources.map(\.kind), tokens: sources.count,
                sizeBytes: packed.count, sha256: digest(packed)
            )], createdAt: "2000-01-01T00:00:00Z"
        )
        return try [(relative, packed), ("receipt.json", JSONEncoder().encode(receipt))].map { path, data in
            (RunFile(path: path, size: data.count, sha256: digest(data)), data)
        }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func visualPack(_ outcome: ReferenceAssetBuildOutcome) throws -> SafetensorsFile {
        try SafetensorsFile.read(from: Data(
            contentsOf: outcome.outputDirectory.appending(path: "refpack/violet.safetensors")
        ))
    }
}
