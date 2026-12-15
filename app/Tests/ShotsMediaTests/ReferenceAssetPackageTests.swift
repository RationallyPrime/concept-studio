import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@Suite("v3 shot packages and safetensors validation")
struct ReferenceAssetPackageTests {
    @Test func manifestsVersionOneTwoAndThreeDecodeCleanly() throws {
        let v1JSON = """
        {"format":"conceptstudio.shot-package","formatVersion":1,"createdBy":"test","frameRate":24,"frameCount":22,
        "shot":{"id":"sh1","name":"1A","sceneID":"sc1","sceneRevision":0},"canvas":{"width":64,"height":64},
        "passes":[],"files":[]}
        """
        let v2JSON = v1JSON.replacingOccurrences(of: "\"formatVersion\":1", with: "\"formatVersion\":2")
        let v1 = try JSONDecoder().decode(PackageManifest.self, from: Data(v1JSON.utf8))
        let v2 = try JSONDecoder().decode(PackageManifest.self, from: Data(v2JSON.utf8))
        #expect(v1.formatVersion == 1 && v1.referenceAssets.isEmpty)
        #expect(v2.formatVersion == 2 && v2.referenceAssets.isEmpty)
        #expect(PackageManifest.currentFormatVersion == 3)
        #expect(PackageManifest.supportedFormatVersions == 1 ... 3)

        let v3 = PackageManifest(
            format: PackageManifest.formatName, formatVersion: 3, createdBy: "test",
            shot: ShotRef(id: "sh1", name: "1A", sceneID: "sc1", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: ShotCanvas(width: 64, height: 64),
            files: [
                PackageFile(role: .refpack, path: "references/refpack/violet.safetensors"),
                PackageFile(role: .refmod, path: "references/refmod/violet.safetensors"),
                PackageFile(role: .refmap, path: "references/reference-map.json"),
            ],
            referenceAssets: [
                ReferenceAssetRef(
                    slug: "violet", name: "Violet", role: .character, roleID: 1, subjectID: 1,
                    tags: ["<Picture 1>"], refpackFile: "references/refpack/violet.safetensors",
                    refmodFile: "references/refmod/violet.safetensors",
                    visualTokensRefPack: 289, visualTokensRefMod: 1024
                ),
            ]
        )
        let roundTrip = try JSONDecoder().decode(PackageManifest.self, from: JSONEncoder().encode(v3))
        #expect(roundTrip == v3)
    }

    @Test func validatorChecksSafetensorsHeaderMagicAndReferenceMapIntegrity() async throws {
        let package = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: package) }

        let refpackPath = "references/refpack/violet.safetensors"
        let refmodPath = "references/refmod/violet.safetensors"
        let refmapPath = "references/reference-map.json"
        let refpackURL = package.appendingPathComponent(refpackPath)
        let refmodURL = package.appendingPathComponent(refmodPath)
        let refmapURL = package.appendingPathComponent(refmapPath)

        try Data("{}".utf8).write(to: package.appendingPathComponent("shot.json"))
        try ReferenceAssetFixtures.writeValidSafetensors(to: refpackURL)
        try ReferenceAssetFixtures.writeValidSafetensors(to: refmodURL)
        try JSONEncoder().encode(ShotReferenceMap()).write(to: refmapURL)

        let manifest = PackageManifest(
            format: PackageManifest.formatName, formatVersion: 3, createdBy: "test",
            shot: ShotRef(id: "sh1", name: "1A", sceneID: "sc1", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: ShotCanvas(width: 64, height: 64),
            files: [
                PackageFile(role: .description, path: "shot.json"),
                PackageFile(role: .refpack, path: refpackPath),
                PackageFile(role: .refmod, path: refmodPath),
                PackageFile(role: .refmap, path: refmapPath),
            ],
            referenceAssets: [
                ReferenceAssetRef(
                    slug: "violet", name: "Violet", role: .character, roleID: 1, subjectID: 1,
                    tags: ["<Picture 1>"], refpackFile: refpackPath, refmodFile: refmodPath
                ),
            ]
        )
        try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("manifest.json"))
        #expect(await PackageValidator.problems(at: package) == [])

        // Truncated file (< 8 bytes).
        try Data([0x01, 0x02]).write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("empty or truncated") })

        // Header length exceeds file size.
        var badLen = Data()
        var huge: UInt64 = 9999
        withUnsafeBytes(of: &huge) { badLen.append(contentsOf: $0) }
        badLen.append(Data("{}".utf8))
        try badLen.write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("header length") })

        // Header parses as JSON array, not JSON object.
        try framedHeader("[1,2,3]").write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("JSON object") })

        // Empty JSON object `{}` header is rejected.
        try framedHeader("{}").write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("empty safetensors header") })

        // A header with only `__metadata__` has no tensors; it is rejected, not trapped on.
        try framedHeader(#"{"__metadata__":{"format":"pt"}}"#).write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("no tensors") })

        // Advisory C: truncated payload (header expects 8 bytes, 0 payload bytes present).
        try framedHeader(#"{"a":{"dtype":"F16","shape":[4],"data_offsets":[0,8]}}"#).write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("invalid tensor entry") })

        // Advisory C: overlapping tensor byte ranges rejected.
        let overlapJSON = #"{"a":{"dtype":"F16","shape":[4],"data_offsets":[0,8]},"#
            + #""b":{"dtype":"F16","shape":[4],"data_offsets":[4,12]}}"#
        var overlap = framedHeader(overlapJSON)
        overlap.append(Data(repeating: 0, count: 12))
        try overlap.write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("overlapping tensor") })

        // Advisory C: unknown dtype rejected.
        var badDtype = framedHeader(#"{"a":{"dtype":"F128","shape":[1],"data_offsets":[0,16]}}"#)
        badDtype.append(Data(repeating: 0, count: 16))
        try badDtype.write(to: refpackURL)
        #expect(await PackageValidator.problems(at: package).allSatisfy { $0.contains("invalid tensor entry") })
    }

    @Test func validatorRejectsTraversalAndEscapingSymlinks() async throws {
        let package = try ReferenceAssetFixtures.makeScratchFolder()
        let outside = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: package)
            try? FileManager.default.removeItem(at: outside)
        }
        let secret = outside.appendingPathComponent("secret.safetensors")
        try ReferenceAssetFixtures.writeValidSafetensors(to: secret)
        try Data("{}".utf8).write(to: package.appendingPathComponent("shot.json"))
        let linkURL = package.appendingPathComponent("references/refpack/link.safetensors")
        try FileManager.default.createDirectory(
            at: linkURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: secret)

        let manifest = PackageManifest(
            format: PackageManifest.formatName, formatVersion: 3, createdBy: "test",
            shot: ShotRef(id: "sh1", name: "1A", sceneID: "sc1", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: ShotCanvas(width: 64, height: 64),
            files: [
                PackageFile(role: .description, path: "shot.json"),
                PackageFile(role: .refpack, path: "../outside.safetensors"),
                PackageFile(role: .refpack, path: "references/refpack/link.safetensors"),
            ]
        )
        try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("manifest.json"))
        let problems = await PackageValidator.problems(at: package)
        #expect(problems.contains { $0.contains("../outside.safetensors escapes the package folder.") })
        #expect(problems.contains { $0.contains("references/refpack/link.safetensors escapes the package folder.") })
        #expect(throws: SafetensorsHeader.ReadError.self) {
            _ = try SafetensorsHeader.read(at: linkURL)
        }
    }

    @Test @MainActor func exporterOmitsDeletedRefPackWhileKeepingValidRefMod() async throws {
        let project = try ReferenceAssetFixtures.makeScratchFolder()
        let out = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: project)
            try? FileManager.default.removeItem(at: out)
        }
        let refFolder = ReferenceAssetCatalog.folder(inProject: project)
        let violet = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "violet", name: "Violet", role: .character, description: "Silver-tipped dark hair",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 1024, includeRefMod: true
        )
        // Delete only the RefPack file on disk; RefMod remains valid (Blocker #5).
        let deletedRefPack = violet.buildDirectory.appendingPathComponent("refpack/violet.safetensors")
        try FileManager.default.removeItem(at: deletedRefPack)

        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "violet"
        let exported = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id,
            options: ExportOptions(passes: [.layout], referenceAssetFolder: refFolder),
            to: FolderDestination(parent: out), progress: { _ in }
        )
        #expect(await PackageValidator.problems(at: exported.url) == [])
        let ref = try #require(exported.manifest.referenceAssets.first)
        #expect(ref.refpackFile == nil && ref.refmodFile == "references/refmod/violet.safetensors" && ref.tags.isEmpty)
        let savedMap = try JSONDecoder().decode(
            ShotReferenceMap.self,
            from: Data(contentsOf: exported.url.appendingPathComponent("references/reference-map.json"))
        )
        #expect(savedMap.groups.isEmpty && savedMap.assets.first?.refpackVisualPath == nil)
    }

    @Test func validatorFlagsMissingRefMapAndUnlistedReferenceArtifact() async throws {
        let package = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: package) }
        try Data("{}".utf8).write(to: package.appendingPathComponent("shot.json"))
        let manifest = PackageManifest(
            format: PackageManifest.formatName, formatVersion: 3, createdBy: "test",
            shot: ShotRef(id: "sh1", name: "1A", sceneID: "sc1", sceneRevision: 0),
            frameRate: 24, frameCount: 22, canvas: ShotCanvas(width: 64, height: 64),
            files: [PackageFile(role: .description, path: "shot.json")],
            referenceAssets: [
                ReferenceAssetRef(
                    slug: "violet", name: "Violet", role: .character,
                    refpackFile: "references/refpack/violet.safetensors"
                ),
            ]
        )
        try JSONEncoder().encode(manifest).write(to: package.appendingPathComponent("manifest.json"))
        let problems = await PackageValidator.problems(at: package)
        #expect(problems.contains { $0.contains("no reference map file") })
        #expect(problems.contains { $0.contains("references/refpack/violet.safetensors") })
    }

    @Test @MainActor func exporterWritesV3PackageWithReferencesMapAndAllowRawPrompt() async throws {
        let project = try ReferenceAssetFixtures.makeScratchFolder()
        let out = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: project)
            try? FileManager.default.removeItem(at: out)
        }

        let refFolder = ReferenceAssetCatalog.folder(inProject: project)
        _ = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "violet", name: "Violet", role: .character, description: "Silver-tipped dark hair",
            visualEntries: [.image, .image], visualTokensRefPack: 578, visualTokensRefMod: 2048,
            includeAudio: true, audioTokens: 320, includeRefMod: true
        )
        _ = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "parapet", name: "Parapet", role: .location,
            description: "Rain-slicked narrow stone bridge", visualEntries: [.image],
            visualTokensRefPack: 289, visualTokensRefMod: 1024, includeRefMod: true
        )

        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "violet"
        scene.shots[0].referenceAssetSlugs = ["parapet", "violet"]
        scene.shots[0].notes.sound = "\"Don't look down,\" she whispers over wind."
        scene.shots[0].notes.music = "Tense low strings."

        let map = ReferenceAssetCatalog.resolve(scene: scene, shot: scene.shots[0], in: refFolder)
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(), referenceMap: map
        )
        scene.shots[0].prompt = ShotPromptCompiler.assembleReference(facts, sections: [
            ReferencePromptTemplate.subjectDefinitions(facts.references),
            "[reference generation] <Subject 1> crosses <Picture 3>.",
            ReferencePromptTemplate.retentionAnalysis(facts.references),
            "<Subject 1> steps carefully along the wet stone bridge shown in <Picture 3>.",
            "\"Don't look down,\" she whispers over wind matching <Audio 1>.",
            "Tense low strings.",
        ], writtenBy: "test-model")

        let options = ExportOptions(passes: [.layout], referenceAssetFolder: refFolder)
        let exported = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: options,
            to: FolderDestination(parent: out), progress: { _ in }
        )

        #expect(await PackageValidator.problems(at: exported.url) == [])
        #expect(exported.manifest.formatVersion == 3)
        #expect(exported.manifest.referenceAssets.map(\.slug) == ["violet", "parapet"])
        let refFiles = exported.manifest.files.filter { [.refpack, .refmod, .refmap].contains($0.role) }
        #expect(Set(refFiles.map(\.path)) == [
            "references/refpack/violet.safetensors",
            "references/refpack/violet.audio.safetensors",
            "references/refmod/violet.safetensors",
            "references/refpack/parapet.safetensors",
            "references/refmod/parapet.safetensors",
            "references/reference-map.json",
        ])

        let savedMap = try JSONDecoder().decode(
            ShotReferenceMap.self,
            from: Data(contentsOf: exported.url.appendingPathComponent("references/reference-map.json"))
        )
        #expect(savedMap.pictureCount == 3 && savedMap.audioCount == 1 && savedMap.allowRawPromptRequired)

        let promptFile = try JSONDecoder().decode(
            PromptFile.self,
            from: Data(contentsOf: exported.url.appendingPathComponent("prompt.json"))
        )
        #expect(promptFile.allowRawPrompt == true && promptFile.problems == [] && promptFile.facts.references
            .count == 3)
        #expect(ExportOptions.standard(inProject: project).referenceAssetFolder == refFolder)

        // Exporting a shot whose prompt still mentions a stale tag records the Catch 4 problem in prompt.json.
        scene.shots[0].prompt?.text += "\n<Subject 9> arrives."
        let out2 = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: out2) }
        let exportedStale = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: options,
            to: FolderDestination(parent: out2), progress: { _ in }
        )
        let stalePrompt = try JSONDecoder().decode(
            PromptFile.self,
            from: Data(contentsOf: exportedStale.url.appendingPathComponent("prompt.json"))
        )
        #expect(stalePrompt.allowRawPrompt == true)
        #expect(stalePrompt.problems.contains { $0.contains("<Subject 9>") })
    }

    /// `shots-export --document` finds the project's reference assets beside the document.
    @Test @MainActor func documentExportFromTheCommandLinePackagesBoundReferences() async throws {
        let project = try ReferenceAssetFixtures.makeScratchFolder()
        let out = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: project)
            try? FileManager.default.removeItem(at: out)
        }
        _ = try ReferenceAssetFixtures.makeAsset(
            in: ReferenceAssetCatalog.folder(inProject: project), slug: "violet", name: "Violet",
            role: .character, description: "Silver-tipped dark hair", visualEntries: [.image],
            visualTokensRefPack: 289, visualTokensRefMod: 1024, includeRefMod: true
        )
        var document = ShotsSamples.twoPersonWalk(small: true)
        document.scenes[0].entities[0].referenceAssetSlug = "violet"
        document.scenes[0].shots[0].referenceAssetSlugs = ["violet"]
        let shotID = document.scenes[0].shots[0].id
        let folder = project.appendingPathComponent(".conceptstudio", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("shots.json")
        try JSONEncoder().encode(document).write(to: path)

        let arguments = ["--document", path.path, "--shot", shotID, "--out", out.path]
        #expect(await ShotsCommandLine.run(arguments: arguments) == 0)
        let shots = try FileManager.default.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        let shotFolder = try #require(shots.first)
        let packages = try FileManager.default.contentsOfDirectory(at: shotFolder, includingPropertiesForKeys: nil)
        let package = try #require(packages.first)
        let manifest = try JSONDecoder().decode(
            PackageManifest.self, from: Data(contentsOf: package.appendingPathComponent("manifest.json"))
        )
        #expect(manifest.referenceAssets.map(\.slug) == ["violet"])
        #expect(manifest.files.contains { $0.path == "references/refpack/violet.safetensors" })
    }

    @Test @MainActor func exporterPreservesMissingSlugsAndAvoidsAudioFilenameCollision() async throws {
        let project = try ReferenceAssetFixtures.makeScratchFolder()
        let outMissing = try ReferenceAssetFixtures.makeScratchFolder()
        let outCollision = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: project)
            try? FileManager.default.removeItem(at: outMissing)
            try? FileManager.default.removeItem(at: outCollision)
        }
        let refFolder = ReferenceAssetCatalog.folder(inProject: project)
        let options = ExportOptions(passes: [.layout], referenceAssetFolder: refFolder)

        // (a) All bound slugs missing on disk -> reference-map.json still exported with missingSlugs.
        var missingScene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        missingScene.entities[0].referenceAssetSlug = "missing-hero"
        missingScene.shots[0].referenceAssetSlugs = ["missing-location"]
        let exportedMissing = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: missingScene, shotID: missingScene.shots[0].id, options: options,
            to: FolderDestination(parent: outMissing), progress: { _ in }
        )
        #expect(await PackageValidator.problems(at: exportedMissing.url) == [])
        let missingMap = try JSONDecoder().decode(
            ShotReferenceMap.self,
            from: Data(contentsOf: exportedMissing.url.appendingPathComponent("references/reference-map.json"))
        )
        #expect(missingMap.missingSlugs == ["missing-hero", "missing-location"] && missingMap.assets.isEmpty)

        // (b) Slug `foo` (with companion audio) + visual slug `foo-audio` + visual slug `foo.audio` never collide.
        _ = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "foo", name: "Foo", role: .character, description: "Hero",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 0,
            includeAudio: true, audioTokens: 320
        )
        _ = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "foo-audio", name: "Foo Audio", role: .location, description: "Room",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 0
        )
        _ = try ReferenceAssetFixtures.makeAsset(
            in: refFolder, slug: "foo.audio", name: "Foo Dot Audio", role: .item, description: "Relic",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 0
        )
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "foo"
        scene.shots[0].referenceAssetSlugs = ["foo-audio", "foo.audio"]
        let exported = try await ShotExporter(catalog: ContentCatalog.bundled()).export(
            scene: scene, shotID: scene.shots[0].id, options: options,
            to: FolderDestination(parent: outCollision), progress: { _ in }
        )
        #expect(await PackageValidator.problems(at: exported.url) == [])
        let paths = exported.manifest.files.filter { $0.role == .refpack }.map(\.path)
        #expect(Set(paths) == [
            "references/refpack/foo.safetensors",
            "references/refpack/foo.audio.safetensors",
            "references/refpack/foo-audio.safetensors",
            "references/refpack/foo.audio-2.safetensors",
        ])
    }

    private func framedHeader(_ json: String) -> Data {
        let bytes = Data(json.utf8)
        var length = UInt64(bytes.count).littleEndian
        var data = Data()
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(bytes)
        return data
    }
}
