@testable import ConceptStudio
import CoreGraphics
import Foundation
import ShotsMedia
import Testing

struct ProjectReferenceLibraryTests {
    @MainActor @Test func conceptFreeBuildStagesOnlyReferenceMedia() async throws {
        let folder = temporaryTestDirectory("project-reference-build")
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try StudioProject.create(at: folder.appendingPathComponent("production"))
        let picture = folder.appendingPathComponent("wardrobe.png")
        let image = try MediaEditor.png(MediaFixtures.image())
        try image.write(to: picture)
        let artifact = Data("test asset".utf8)
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: "wardrobe", name: "Wardrobe", role: .outfit, artifacts: [
                .init(
                    kind: .refpackVisual,
                    path: "refpack/wardrobe.safetensors",
                    sizeBytes: artifact.count,
                    sha256: sha256(artifact)
                ),
            ]
        )
        let session = makeTestSession()
        session.project = project
        let agent = try FakeReferenceAssetAgent(
            outputs: ["receipt.json": JSONEncoder().encode(receipt), "refpack/wardrobe.safetensors": artifact],
            logText: "[refasset] complete wardrobe"
        )
        session.gpu.agent = agent
        session.gpu.pod = RentedPod(id: "test", status: "RUNNING", cost: 0.89, gpu: .init(count: 1))
        session.gpu.updateServiceState([AgentService(
            name: "build-reference-asset", state: "idle", groupAlive: false, available: true, supportsHFToken: true
        )])
        let request = ReferenceAssetBuildRequest(
            slug: "wardrobe", name: "Wardrobe", trigger: nil, config: ConceptReferenceConfig(role: .outfit),
            visualInputs: [.init(sampleID: picture.lastPathComponent, fileURL: picture, kind: .image)],
            audioInput: nil
        )
        let task = session.buildReferenceAsset(
            request, onProgress: { _ in }, onSuccess: { _ in },
            onFailure: { Issue.record("Reference build failed: \($0)") }
        )
        try await #require(task).value
        let files = await agent.uploads
        let upload = try #require(files.first { $0.name == "s0001.png" })
        #expect(upload.data == image)
        let manifestBytes = try #require(files.first { $0.name == "manifest.json" }?.data)
        let manifest = try JSONDecoder().decode(ReferenceAssetManifest.self, from: manifestBytes)
        #expect(manifest.trigger == nil && manifest.role == .outfit)
        #expect(project.job.concepts.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: project.imagesDirectory.path).isEmpty)
        let asset = try #require(ProjectReferenceLibrary.records(in: project.directory).first)
        let rebuilt = try #require(ProjectReferenceSources.load(for: asset, in: project.directory))
        #expect(rebuilt.visualInputs.first?.fileURL.path.contains("/reference-assets/sources/wardrobe/") == true)
        #expect(rebuilt.config.useMasksForRefMod == false)
    }

    @Test func importChecksReceiptAndUsesDestinationSlug() throws {
        let folder = temporaryTestDirectory("project-reference-import")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let destination = folder.appendingPathComponent("destination")
        let original = try writeBuild(in: source, id: "old", date: "2026-12-01T00:00:00Z")
        try ProjectReferenceLibrary.importBuild(original, from: source, as: "violet", into: destination)

        let latest = try writeBuild(in: source, id: "new", date: "2026-12-02T00:00:00Z")
        try ProjectReferenceLibrary.importBuild(latest, from: source, as: "violet", into: destination)
        try ProjectReferenceLibrary.importBuild(latest, from: source, as: "violet-copy", into: destination)
        let records = ProjectReferenceLibrary.records(in: destination)
        #expect(Set(records.map(\.slug)) == ["violet", "violet-copy"])
        #expect(records.first { $0.slug == "violet" }?.receipt.createdAt == latest.receipt.createdAt)
        #expect(ReferenceAssetSafetensors.bundleInputs(for: records).map(\.slug) == records.map(\.slug))
        let copy = try #require(records.first { $0.slug == "violet-copy" })
        let copyReceipt = try Data(contentsOf: copy.buildDirectory.appendingPathComponent("receipt.json"))
        let fields = try #require(JSONSerialization.jsonObject(with: copyReceipt) as? [String: Any])
        #expect(fields["vae_source_revision"] as? String == "pod-pin")
        #expect(ProjectReferenceSources.load(for: copy, in: destination) == nil)

        let corrupt = try writeBuild(in: source, id: "corrupt", date: "2026-12-03T00:00:00Z")
        try Data("overwritten".utf8).write(to: #require(corrupt.artifactURL(for: .refpackVisual)))
        #expect(throws: Error.self) {
            try ProjectReferenceLibrary.importBuild(corrupt, from: source, as: "violet", into: destination)
        }
        #expect(ProjectReferenceLibrary.records(in: destination) == records)
    }

    @Test func reimportRestoresMixedSourceMediaForTheSameBuild() throws {
        let folder = temporaryTestDirectory("reference-source-reimport")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let destination = folder.appendingPathComponent("destination")
        let build = try writeBuild(in: source, id: "build", date: "2026-12-02T00:00:00Z")
        try ProjectReferenceLibrary.importBuild(build, from: source, as: "violet", into: destination)
        let copy = try #require(ProjectReferenceLibrary.records(in: destination).first)
        #expect(ProjectReferenceSources.load(for: copy, in: destination) == nil)

        let still = folder.appendingPathComponent("portrait.png")
        let audio = folder.appendingPathComponent("voice.wav")
        try Data("still".utf8).write(to: still)
        try Data("voice".utf8).write(to: audio)
        let request = ReferenceAssetBuildRequest(
            slug: "violet", name: "Violet", trigger: nil, config: ConceptReferenceConfig(role: .character),
            visualInputs: [.init(sampleID: "portrait", fileURL: still, kind: .image)],
            audioInput: .init(sampleID: "voice", fileURL: audio, kind: .audio)
        )
        try ProjectReferenceSources.save(request, buildID: "build", in: source)
        try ProjectReferenceLibrary.importBuild(build, from: source, as: "violet", into: destination)
        let restored = try #require(ProjectReferenceSources.load(for: copy, in: destination))
        #expect(restored.visualInputs.map(\.kind) == [.image] && restored.audioInput?.kind == .audio)
        #expect(restored.visualInputs.first?.fileURL.path.hasPrefix(destination.resolvingSymlinksInPath().path) == true)
        #expect(ProjectReferenceLibrary.records(in: destination) == [copy])
    }

    @Test func importsAFlatLegacyBuildUnderItsExistingSlug() throws {
        let folder = temporaryTestDirectory("flat-reference-import")
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let destination = folder.appendingPathComponent("destination")
        let flat = try writeBuild(in: source, id: nil, date: "2026-11-29T00:00:00Z")
        try ProjectReferenceLibrary.importBuild(flat, from: source, as: "violet", into: destination)
        let copy = try #require(ProjectReferenceLibrary.records(in: destination).first)
        #expect(copy.slug == "violet")
        #expect(copy.receipt == flat.receipt)
    }

    @Test func subjectLiftProducesAnActualCutout() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let portrait = try #require(project.images.first { $0.id == "studio.jpg" })
        let storage = CharacterCutFiles()
        let output = try storage.cut(
            ReferenceAssetBuildInput(sampleID: portrait.id, fileURL: portrait.url, kind: .image), index: 0
        )
        let cutout = try MediaEditor.orientedImage(Data(contentsOf: output))
        let source = try MediaEditor.orientedImage(Data(contentsOf: portrait.url))
        #expect(cutout.width == source.width && cutout.height == source.height)
        let data = try #require(cutout.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        let hasWhiteCorner = (0 ..< 3).allSatisfy { bytes[$0] == 255 }
        #expect(hasWhiteCorner)
    }

    @Test func whiteCutUsesBothMasksAndPreservesWhiteOutsideThem() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let rgb = try #require(CGContext(
            data: nil, width: 3, height: 1, bitsPerComponent: 8, bytesPerRow: 12,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        rgb.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        rgb.fill(CGRect(x: 0, y: 0, width: 3, height: 1))
        let source = try #require(rgb.makeImage())
        let subject = try mask([255, 255, 0])
        let exclusion = try mask([255, 0, 255])
        let result = try CharacterCutFiles.whiteBackground(source, subject: subject, exclusion: exclusion)
        let bytes = try #require(result.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(bytes))
        #expect(Array(UnsafeBufferPointer(start: pixels, count: 3)) == [255, 0, 0])
        #expect(Array(UnsafeBufferPointer(start: pixels + 4, count: 3)) == [255, 255, 255])
        #expect(Array(UnsafeBufferPointer(start: pixels + 8, count: 3)) == [255, 255, 255])
    }

    private func mask(_ values: [UInt8]) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(values) as CFData))
        return try #require(CGImage(
            width: values.count, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: values.count,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func writeBuild(in project: URL, id: String?, date: String) throws -> ReferenceAssetRecord {
        let slugFolder = ReferenceAssetPaths.rootFolder(in: project).appendingPathComponent("violet", isDirectory: true)
        let directory = id.map { slugFolder.appendingPathComponent($0, isDirectory: true) } ?? slugFolder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifact = Data("fixture".utf8)
        try artifact.write(to: directory.appendingPathComponent("pack.safetensors"))
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: "violet", name: "Violet", role: .character, artifacts: [
                .init(
                    kind: .refpackVisual,
                    path: "pack.safetensors",
                    sizeBytes: artifact.count,
                    sha256: sha256(artifact)
                ),
            ],
            createdAt: date
        )
        let data = try JSONEncoder().encode(receipt)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["vae_source_revision"] = "pod-pin"
        try JSONSerialization.data(withJSONObject: fields).write(to: directory.appendingPathComponent("receipt.json"))
        return ReferenceAssetRecord(receipt: receipt, buildDirectory: directory)
    }
}
