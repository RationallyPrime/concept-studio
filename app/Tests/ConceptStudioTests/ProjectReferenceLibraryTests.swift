import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import ShotsMedia
import Testing

struct ProjectReferenceLibraryTests {
    /// No language model is connected here, so the build also proves that written text never needs one.
    @MainActor @Test func conceptFreeBuildKeepsTypedTextAndStagesOnlyReferenceMedia() async throws {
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
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let (session, agent) = try await buildSession(
            project: project, preferences: preferences.defaults,
            outputs: ["receipt.json": JSONEncoder().encode(receipt), "refpack/wardrobe.safetensors": artifact],
            slug: "wardrobe"
        )
        let request = ReferenceAssetBuildRequest(
            slug: "wardrobe", name: "Wardrobe", trigger: nil,
            config: ConceptReferenceConfig(
                role: .outfit,
                referenceDescription: "Black leather flight vest."
            ),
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
        #expect(manifest.description == "Black leather flight vest.")
        #expect(project.job.concepts.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: project.imagesDirectory.path).isEmpty)
        let asset = try #require(ProjectReferenceLibrary.records(in: project.directory).first)
        let rebuilt = try #require(ProjectReferenceSources.load(for: asset, in: project.directory))
        #expect(rebuilt.visualInputs.first?.fileURL.path.contains("/reference-assets/sources/wardrobe/") == true)
        #expect(rebuilt.config.role == .outfit)
    }

    @MainActor @Test func buildAutomaticallyWritesRefPackTextWithCaptionerAndSyncsCastAsset() async throws {
        let folder = temporaryTestDirectory("refpack-auto-caption")
        defer { try? FileManager.default.removeItem(at: folder) }
        var production = try ProductionProject.create(at: folder.appendingPathComponent("prod"))
        let asset = production.newAsset(name: "Violet", role: .character)
        try production.storeAsset(asset)
        let picture = folder.appendingPathComponent("violet.png")
        try MediaEditor.png(MediaFixtures.image()).write(to: picture)
        let artifact = Data("test refpack".utf8)
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: asset.slug, name: asset.name, role: .character,
            description: "Character reference showing Violet.",
            artifacts: [
                .init(
                    kind: .refpackVisual,
                    path: "refpack/violet.safetensors",
                    sizeBytes: artifact.count,
                    sha256: sha256(artifact)
                ),
            ]
        )
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let project = try StudioProject.create(at: folder.appendingPathComponent("helper"))
        let (session, agent) = try await buildSession(
            project: project, preferences: preferences.defaults,
            outputs: ["receipt.json": JSONEncoder().encode(receipt), "refpack/violet.safetensors": artifact],
            slug: asset.slug
        )
        session.demoMode = true
        session.production = production
        let request = ReferenceAssetBuildRequest(
            slug: asset.slug, name: asset.name, trigger: nil,
            config: ConceptReferenceConfig(role: .character),
            visualInputs: [.init(sampleID: picture.lastPathComponent, fileURL: picture, kind: .image)],
            audioInput: nil
        )
        let task = session.buildReferenceAsset(
            request, in: production.directory, onProgress: { _ in }, onSuccess: { _ in },
            onFailure: { Issue.record("Build failed: \($0)") }
        )
        try await #require(task).value
        let manifestBytes = try #require(await agent.uploads.first { $0.name == "manifest.json" }?.data)
        let manifest = try JSONDecoder().decode(ReferenceAssetManifest.self, from: manifestBytes)
        #expect(manifest.description == "Character reference showing Violet.")
        #expect(session.production?.assets.first?.description == "Character reference showing Violet.")

        // Receipt stays immutable when the asset text is edited on Cast & World.
        var edited = try #require(session.production?.assets.first)
        edited.description = "Updated RefPack description on asset."
        try session.production?.storeAsset(edited)
        let built = try #require(ProjectReferenceLibrary.records(in: production.directory).first)
        #expect(built.description == "Character reference showing Violet.")
        #expect(session.production?.assets.first { $0.id == edited.id }?.description
            == "Updated RefPack description on asset.")

        // Queued/recovered builds also sync to ProductionAsset when untouched since submission,
        // and preserve edits made while the build was queued.
        let v2Receipt = ReferenceAssetReceipt(
            slug: asset.slug, name: asset.name, trigger: nil, role: .character, conceptType: "identity",
            description: "Queued v2 RefPack description.", createdAt: "2026-12-11T01:00:00Z"
        )
        let v2Outcome = ReferenceAssetBuildOutcome(
            buildID: "queued-v2", slug: asset.slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: asset.slug, buildID: "queued-v2"),
            outputDirectory: production.directory, receipt: v2Receipt
        )
        var queuedRequest = request
        queuedRequest.priorAssetDescription = "Updated RefPack description on asset."
        try session.recordReferenceBuild(v2Outcome, request: queuedRequest, in: production.directory)
        #expect(session.production?.assets.first?.description == "Queued v2 RefPack description.")

        // Stale priorAssetDescription means the user edited the asset while queued: do not overwrite.
        let v3Receipt = ReferenceAssetReceipt(
            slug: asset.slug, name: asset.name, trigger: nil, role: .character, conceptType: "identity",
            description: "Stale v3 caption.", createdAt: "2026-12-11T02:00:00Z"
        )
        let v3Outcome = ReferenceAssetBuildOutcome(
            buildID: "queued-v3", slug: asset.slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: asset.slug, buildID: "queued-v3"),
            outputDirectory: production.directory, receipt: v3Receipt
        )
        try session.recordReferenceBuild(v3Outcome, request: queuedRequest, in: production.directory)
        #expect(session.production?.assets.first?.description == "Queued v2 RefPack description.")
    }

    @MainActor @Test func restoringLegacySourcesKeepsConceptOwnerAndBuildSettings() async throws {
        let directory = temporaryTestDirectory("legacy-concept-reference")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = try StudioProject.create(at: directory)
        let concept = try Concept(trigger: "VIOLET", targetConcept: .facialIdentity)
        project.job = try Job(concepts: [concept])
        let image = try MediaEditor.png(MediaFixtures.image())
        let picture = project.imagesDirectory.appendingPathComponent("portrait.png")
        try image.write(to: picture)
        project.images = [ProjectImage(url: picture)]

        let config = ConceptReferenceConfig(
            role: .character, referenceDescription: "Silver-tipped dark braid.",
            selectedMediaNames: [picture.lastPathComponent],
            referenceMegapixels: 0.5, videoFramePolicy: .trimTail
        )
        let artifact = Data("fixture".utf8)
        let owned = try writeOwnedBuild(in: directory, concept: concept, config: config, picture: picture, image: image)
        let priorRequest = ReferenceAssetBuildRequest(
            slug: "violet", name: "Violet", trigger: nil, config: config,
            visualInputs: [.init(sampleID: picture.lastPathComponent, fileURL: picture, kind: .image)],
            audioInput: nil
        )
        try ProjectReferenceSources.save(priorRequest, buildID: owned.buildID, in: directory)
        // Simulate a rebuild from the earlier app after the editor dropped the trigger.
        let legacy = try writeBuild(in: directory, id: "detached-build", date: "2026-02-01T00:00:00Z")
        var detachedReceipt = owned.receipt
        detachedReceipt.trigger = nil
        detachedReceipt.createdAt = "2026-02-01T00:00:00Z"
        try JSONEncoder().encode(detachedReceipt)
            .write(to: legacy.buildDirectory.appendingPathComponent("receipt.json"))
        let state = ProjectAppState(referenceConfigs: [concept.trigger: config], builtReferenceAssets: [owned])
        let missing = ReferenceScreenLibrary(project: project, state: state)
        let row = try #require(missing.entries.first)
        #expect(row.entry.asset.buildDirectory == legacy.buildDirectory)
        #expect(row.entry.rebuildRequest == nil)
        let restoration = try #require(row.restoration)
        #expect(restoration.trigger == concept.trigger)
        #expect(restoration.config == config && !restoration.cutOntoWhite)
        let saved = ReferenceAssetBuildRequest(
            slug: "violet", name: "Violet", trigger: restoration.trigger, config: restoration.config,
            visualInputs: [.init(sampleID: "portrait.png", fileURL: picture, kind: .image)],
            audioInput: nil
        )
        // The catalog snapshot retains the absence of media until explicitly refreshed.
        try ProjectReferenceSources.save(saved, buildID: "detached-build", in: directory)
        #expect(missing.entries.first?.entry.rebuildRequest == nil)
        let refreshed = ReferenceScreenLibrary(project: project, state: state)
        let request = try #require(refreshed.entries.first?.entry.rebuildRequest)
        #expect(request.trigger == concept.trigger && request.config == config)

        let conceptRequest = try StudioSession.makeReferenceAssetBuildRequest(
            for: concept, config: config, in: project, built: [owned]
        )
        #expect(conceptRequest.trigger == concept.trigger && conceptRequest.slug == "violet")
        #expect(throws: Error.self) {
            try StudioSession.makeReferenceAssetBuildRequest(for: concept, config: config, in: project)
        }

        let outsideProject = directory.appendingPathComponent("external-project")
        let external = try writeBuild(in: outsideProject, id: "imported", date: "2026-03-01T00:00:00Z")
        try ProjectReferenceLibrary.importBuild(external, from: outsideProject, as: "violet", into: directory)
        let imported = try #require(ProjectReferenceLibrary.records(in: directory).first)
        #expect(ProjectReferenceLibrary.owner(of: imported, in: directory, built: [owned]) == nil)
        try FileManager.default.removeItem(at: imported.buildDirectory)

        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let (session, agent) = try await buildSession(
            project: project, preferences: preferences.defaults, outputs: [
                "receipt.json": JSONEncoder().encode(owned.receipt),
                "pack.safetensors": artifact,
            ], slug: "violet"
        )
        session.projectState = state
        let task = session.buildReferenceAsset(
            request, onProgress: { _ in }, onSuccess: { _ in },
            onFailure: { Issue.record("Rebuild failed: \($0)") }
        )
        try await #require(task).value
        try await expectUploadedManifest(from: agent, matching: request)
        #expect(session.projectState.latestBuiltReferenceAsset(forTrigger: concept.trigger)?.buildID != owned.buildID)
    }

    @Test func restoresRecordedOptionsEvenWhenSavedMediaIsMissing() throws {
        let directory = temporaryTestDirectory("reference-original-options")
        defer { try? FileManager.default.removeItem(at: directory) }
        let build = try writeBuild(in: directory, id: "older", date: "2026-02-01T00:00:00Z")
        let media = directory.appendingPathComponent("portrait.png")
        try Data("portrait".utf8).write(to: media)
        let config = ConceptReferenceConfig(
            role: .character, referenceMegapixels: 0.5, videoFramePolicy: .trimTail
        )
        let request = ReferenceAssetBuildRequest(
            slug: build.slug, name: build.name, trigger: nil, config: config,
            visualInputs: [.init(sampleID: "portrait.png", fileURL: media, kind: .image)],
            audioInput: nil
        )
        try ProjectReferenceSources.save(request, buildID: "older", in: directory)
        let saved = try #require(ProjectReferenceSources.load(for: build, in: directory))
        try FileManager.default.removeItem(at: #require(saved.visualInputs.first?.fileURL))
        let row = ReferenceLibraryEntry(asset: build, in: directory)
        let restoration = ReferenceSourceRestoration(entry: row, owner: nil, conceptConfig: nil)
        #expect(row.rebuildRequest == nil)
        #expect(restoration.config == config)
        #expect(restoration.missingSettings.isEmpty && restoration.trigger == nil && !restoration.cutOntoWhite)
    }

    @Test func recoversVideoFramePolicyFromLegacyHeader() throws {
        let directory = temporaryTestDirectory("reference-legacy-receipt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let build = try writeBuild(in: directory, id: "older", date: "2026-02-01T00:00:00Z")
        let rawManifest = #"{"entries":[{"kind":"video","frame_policy":"trim tail"}]}"#
        let pack = try #require(build.artifactURL(for: .refpackVisual))
        try SafetensorsFile(
            metadata: [ReferenceAssetSafetensors.refPackMetaKey: rawManifest],
            tensors: ["latent": SafetensorsTensor(dtype: "U8", shape: [1], data: Data([0]))]
        ).write(to: pack)
        let lowLevel = ReferenceAssetReceipt(
            slug: build.slug, name: build.name, role: .reference, conceptType: "generic",
            referenceMegapixels: 0.65,
            sources: [
                .init(filename: "portrait.png", kind: .image),
                .init(filename: "clip.mp4", kind: .video),
            ],
            artifacts: [
                .init(kind: .refpackVisual, path: "pack.safetensors", entryKinds: [.video]),
            ]
        )
        let receiptURL = build.buildDirectory.appendingPathComponent("receipt.json")
        try JSONEncoder().encode(lowLevel).write(to: receiptURL)
        let asset = try #require(ProjectReferenceLibrary.records(in: directory).first)
        let row = ReferenceLibraryEntry(asset: asset, in: directory)
        let restoration = ReferenceSourceRestoration(entry: row, owner: nil, conceptConfig: nil)
        #expect(restoration.config.referenceMegapixels == 0.65)
        #expect(restoration.config.videoFramePolicy == .trimTail)
        #expect(restoration.missingSettings.isEmpty)

        var portable = lowLevel
        portable.videoFramePolicy = .padFinalFrame
        try JSONEncoder().encode(portable).write(to: receiptURL)
        let refreshed = try #require(ProjectReferenceLibrary.records(in: directory).first)
        let recovered = ReferenceSourceRestoration(
            entry: ReferenceLibraryEntry(asset: refreshed, in: directory), owner: nil, conceptConfig: nil
        )
        #expect(recovered.config.videoFramePolicy == .padFinalFrame)
        #expect(recovered.missingSettings.isEmpty)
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
}

@MainActor
extension ProjectReferenceLibraryTests {
    /// Typed words that were never saved must not be paid for, or come back over the saved ones, once the person has
    /// chosen the saved ones.
    @Test func aRebuildUsesTheTextThePersonChoseToKeep() async throws {
        let folder = temporaryTestDirectory("refpack-kept-text")
        defer { try? FileManager.default.removeItem(at: folder) }
        var production = try ProductionProject.create(at: folder.appendingPathComponent("prod"))
        var asset = production.newAsset(name: "Violet", role: .character)
        asset.description = "A grey coat."
        try production.storeAsset(asset)
        let picture = folder.appendingPathComponent("violet.png")
        let image = try MediaEditor.png(MediaFixtures.image())
        try image.write(to: picture)
        let config = ConceptReferenceConfig(role: .character, referenceDescription: "A grey coat.")
        let concept = try Concept(trigger: "VIOLET", targetConcept: .facialIdentity)
        let old = try writeOwnedBuild(
            in: production.directory, concept: concept, config: config, picture: picture, image: image
        )
        try ProjectReferenceSources.save(ReferenceAssetBuildRequest(
            slug: asset.slug, name: asset.name, trigger: nil, config: config,
            visualInputs: [.init(sampleID: picture.lastPathComponent, fileURL: picture, kind: .image)],
            audioInput: nil
        ), buildID: old.buildID, in: production.directory)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let (session, agent) = try await buildSession(
            project: StudioProject.create(at: folder.appendingPathComponent("helper")),
            preferences: preferences.defaults, outputs: [:], slug: asset.slug
        )
        session.production = production
        session.castSelection = asset.id
        session.selectCast()
        let controls = ShotControls(content: CastWorldView(session: session))
        defer { controls.close() }
        try await controls.write(" A scar.", in: "RefPack text")
        let other = try ProductionProject.open(at: production.directory), part = FilmPart.description(asset.id)
        try other.change(part, to: "A red coat.", basedOn: other.read(part).version, by: .agent, named: "Describe")

        try await controls.press("Rebuild RefPack")
        let conflict = try #require(session.conflict)
        #expect(conflict.saved == "A red coat." && conflict.mine.contains("A scar."))
        #expect(!session.busy)
        session.conflict = nil
        conflict.keepSaved()
        try #require(await eventually { controls.words(in: "RefPack text") == "A red coat." })

        try await controls.press("Rebuild RefPack")
        try #require(await eventually { !session.busy })
        let uploads = await agent.uploads.filter { $0.name == "manifest.json" }
        let built = try uploads.map { try JSONDecoder().decode(ReferenceAssetManifest.self, from: $0.data).description }
        #expect(built == ["A red coat."])
        #expect(session.conflict == nil)
        #expect(try ProductionProject.open(at: production.directory).read(part).text == "A red coat.")
    }
}

private extension ProjectReferenceLibraryTests {
    func expectUploadedManifest(
        from agent: FakeReferenceAssetAgent, matching request: ReferenceAssetBuildRequest
    ) async throws {
        let uploads = await agent.uploads
        let manifestBytes = try #require(uploads.first { $0.name == "manifest.json" }?.data)
        let manifest = try JSONDecoder().decode(ReferenceAssetManifest.self, from: manifestBytes)
        #expect(manifest.trigger == request.trigger && manifest.slug == request.slug)
        #expect(manifest.referenceMegapixels == request.config.referenceMegapixels)
        #expect(manifest.videoFramePolicy == request.config.videoFramePolicy)
        #expect(manifest.sources.first?.originalName == request.visualInputs.first?.sampleID)
    }

    func writeOwnedBuild(
        in directory: URL, concept: Concept, config: ConceptReferenceConfig, picture: URL, image: Data
    ) throws -> BuiltReferenceAsset {
        let initial = try writeBuild(in: directory, id: "concept-build", date: "2026-01-01T00:00:00Z")
        let artifact = Data("fixture".utf8)
        let artifacts: [ReferenceAssetArtifact] = [
            .init(
                kind: .refpackVisual, path: "pack.safetensors", tokens: 1, sizeBytes: artifact.count,
                sha256: sha256(artifact)
            ),
        ]
        let originalReceipt = ReferenceAssetReceipt(
            slug: "violet", name: "Violet", trigger: concept.trigger, role: .character, conceptType: "identity",
            description: config.referenceDescription,
            referenceMegapixels: config.referenceMegapixels, videoFramePolicy: config.videoFramePolicy,
            sources: [.init(
                filename: "s0001.png", originalName: picture.lastPathComponent, kind: .image,
                sha256: sha256(image)
            )],
            artifacts: artifacts, createdAt: "2026-01-01T00:00:00Z"
        )
        try JSONEncoder().encode(originalReceipt)
            .write(to: initial.buildDirectory.appendingPathComponent("receipt.json"))
        return BuiltReferenceAsset(
            buildID: "concept-build", slug: "violet", trigger: concept.trigger,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: "violet", buildID: "concept-build"),
            receipt: originalReceipt, createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    @MainActor func buildSession(
        project: StudioProject, preferences: UserDefaults, outputs: [String: Data], slug: String
    ) async throws -> (StudioSession, FakeReferenceAssetAgent) {
        let session = makeTestSession(preferences: preferences)
        _ = try await connectComputePod(to: session)
        // Exercise the existing agent without a published RefPack image.
        session.gpu.serverlessWorkerImage = nil
        session.project = project
        let agent = FakeReferenceAssetAgent(outputs: outputs, logText: "[refasset] complete \(slug)")
        try await agent.useGuard(#require(session.gpu.agent))
        session.gpu.agent = agent
        session.gpu.updateServiceState([AgentService(
            name: "build-reference-asset", state: "idle", groupAlive: false, available: true, supportsHFToken: true
        )])
        return (session, agent)
    }

    func mask(_ values: [UInt8]) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(values) as CFData))
        return try #require(CGImage(
            width: values.count, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: values.count,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    func writeBuild(in project: URL, id: String?, date: String) throws -> ReferenceAssetRecord {
        let slugFolder = ReferenceAssetPaths.rootFolder(in: project).appendingPathComponent("violet", isDirectory: true)
        let directory = id.map { slugFolder.appendingPathComponent($0, isDirectory: true) } ?? slugFolder
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let artifact = Data("fixture".utf8)
        try artifact.write(to: directory.appendingPathComponent("pack.safetensors"))
        let receipt = ShotsMedia.ReferenceAssetReceipt(
            slug: "violet", name: "Violet", role: .character, vaeSourceRevision: "pod-pin", artifacts: [
                .init(
                    kind: .refpackVisual,
                    path: "pack.safetensors",
                    sizeBytes: artifact.count,
                    sha256: sha256(artifact)
                ),
            ],
            createdAt: date
        )
        try JSONEncoder().encode(receipt).write(to: directory.appendingPathComponent("receipt.json"))
        return ReferenceAssetRecord(receipt: receipt, buildDirectory: directory)
    }
}
