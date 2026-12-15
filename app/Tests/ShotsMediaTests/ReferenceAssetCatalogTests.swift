import ConceptCore
import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

@Suite("Reference asset catalog, maps and prompts")
struct ReferenceAssetCatalogTests {
    @Test func referenceSectionsUseTheNumberOfMediaTagsAndPreserveAuthoredText() {
        let refs = [
            PromptFacts.Reference(
                slug: "coat", name: "Coat", role: .outfit, roleID: 1,
                tags: ["<Picture 1>", "<Picture 2>"], description: "A checked jacket."
            ),
            .init(
                slug: "room", name: "Room", role: .location, roleID: 1,
                tags: ["<Picture 3>", "<Picture 4>"]
            ),
            .init(
                slug: "voice",
                name: "Voice",
                role: .audio,
                roleID: 1,
                tags: ["<Audio 1>"],
                description: "A quiet voice."
            ),
        ]
        let fields = ReferencePromptTemplate.sharedSections(for: refs, setting: "The door opens.")
        #expect(fields[0].contains("<Picture 1> and <Picture 2> supply the outfit reference: A checked jacket."))
        #expect(fields[0].contains("<Picture 3> and <Picture 4> define the location"))
        #expect(fields[0].contains("<Audio 1> supplies an audio reference: A quiet voice."))
        #expect(fields[1] == "summary: The door opens.")
    }

    @Test func summaryKeepsTheCastAndTheLocationTogether() {
        let refs = [
            PromptFacts.Reference(
                slug: "a", name: "A", role: .character, roleID: 1, subjectTag: "<Subject 1>", tags: ["<Picture 1>"]
            ),
            .init(slug: "b", name: "B", role: .character, roleID: 2, subjectTag: "<Subject 2>", tags: ["<Picture 2>"]),
            .init(slug: "room", name: "Room", role: .location, roleID: 1, tags: ["<Picture 3>"]),
        ]
        let sections = ReferencePromptTemplate.sharedSections(for: refs)
        #expect(sections[1] == "summary: [reference generation] One continuous shot of <Subject 1> and <Subject 2> "
            + "in the location shown in <Picture 3>.")
    }

    @Test func catalogScansLatestReceiptPerSlugAndSkipsBrokenBuilds() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let oldBuild = root.appendingPathComponent("violet/20261129-100000", isDirectory: true)
        let newBuild = root.appendingPathComponent("violet/20261130-120000", isDirectory: true)
        let brokenBuild = root.appendingPathComponent("broken/20261130-130000", isDirectory: true)

        try ReferenceAssetFixtures.writeBuiltAsset(
            in: oldBuild,
            receipt: ReferenceAssetReceipt(
                slug: "violet", name: "Violet Old", role: .character, description: "Older build",
                visualTokensRefPack: 400,
                artifacts: [ReferenceAssetArtifact(
                    kind: .refpackVisual, path: "refpack/violet.safetensors",
                    entryCount: 1, entryKinds: [.image], tokens: 400
                )],
                createdAt: "2026-11-29T10:00:00Z"
            )
        )
        try ReferenceAssetFixtures.writeBuiltAsset(
            in: newBuild,
            receipt: ReferenceAssetReceipt(
                slug: "violet", name: "Violet Sorrengail", trigger: "VIOLET", role: .character,
                conceptType: "identity", description: "Young woman with dark hair silver-tipped at the ends.",
                visualTokensRefPack: 867, visualTokensRefMod: 2048, audioTokens: 320,
                artifacts: [
                    ReferenceAssetArtifact(
                        kind: .refpackVisual, path: "refpack/violet.safetensors", format: "bexplains.refpack",
                        formatVersion: 1, target: "h3", entryCount: 3, entryKinds: [.image, .image, .image], tokens: 867
                    ),
                    ReferenceAssetArtifact(
                        kind: .refpackAudio, path: "refpack/violet-audio.safetensors", format: "bexplains.refpack",
                        formatVersion: 1, target: "h3_video", entryCount: 1, entryKinds: [.audio], tokens: 320
                    ),
                ],
                createdAt: "2026-11-30T12:00:00Z"
            )
        )
        // Missing safetensors artifact on disk -> ignored by catalog scan.
        try FileManager.default.createDirectory(at: brokenBuild, withIntermediateDirectories: true)
        let brokenReceipt = ReferenceAssetReceipt(
            slug: "broken", name: "Broken", role: .item,
            artifacts: [ReferenceAssetArtifact(kind: .refpackVisual, path: "refpack/broken.safetensors")]
        )
        try JSONEncoder().encode(brokenReceipt).write(to: brokenBuild.appendingPathComponent("receipt.json"))

        let scanned = ReferenceAssetCatalog.scan(in: root)
        #expect(scanned.map(\.slug) == ["violet"])
        #expect(scanned.first?.name == "Violet Sorrengail")
        #expect(scanned.first?.totalTokensRefPack == 1187)
    }

    @Test func catalogScansOptionalReferenceSetBundles() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let bundlesDir = root.appendingPathComponent("bundles", isDirectory: true)
        try FileManager.default.createDirectory(at: bundlesDir, withIntermediateDirectories: true)
        let bundleMeta: [String: Any] = [
            "format": "bexplains.references",
            "version": 1,
            "name": "parapet-cast",
            "references": [
                "target": "h3_video",
                "groups": [[
                    "name": "violet", "role": "character", "role_id": 1, "subject_id": 1,
                    "entries": [["kind": "image"], ["kind": "image"]],
                ]],
            ],
        ]
        let metaString = try String(bytes: JSONSerialization.data(withJSONObject: bundleMeta), encoding: .utf8) ?? "{}"
        try ReferenceAssetFixtures.writeValidSafetensors(
            to: bundlesDir.appendingPathComponent("parapet-cast.references.safetensors"),
            metadata: ["bexplains_references": metaString]
        )

        let bundles = ReferenceAssetCatalog.scanBundles(in: root)
        #expect(bundles.map(\.slug) == ["parapet-cast"])
        #expect(bundles.first?.groups.first?.subjectID == 1)
        #expect(bundles.first?.groups.first?.entryKinds == [.image, .image])
    }

    @Test func postMergeMapDeduplicatesSharesSubjectNamespaceAndOrdersByPresentationKind() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let catalog = try [
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "violet", name: "Violet", role: .character,
                description: "Dark hair silver-tipped at the ends", visualEntries: [.image, .image],
                visualTokensRefPack: 578, visualTokensRefMod: 2048, includeAudio: true, audioTokens: 320
            ),
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "flight-swoop", name: "Flight Swoop", role: .motion,
                description: "Banking dragon dive", visualEntries: [.video],
                visualTokensRefPack: 1400, visualTokensRefMod: 1400
            ),
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "tairn", name: "Tairn", role: .subject,
                description: "Massive obsidian-black dragon with golden eyes", visualEntries: [.image, .image],
                visualTokensRefPack: 600, visualTokensRefMod: 2048
            ),
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "alloy-dagger", name: "Alloy Dagger", role: .item,
                description: "Runed obsidian-hilted dagger", visualEntries: [.image],
                visualTokensRefPack: 289, visualTokensRefMod: 1024
            ),
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "parapet", name: "Parapet", role: .location,
                description: "Rain-slicked narrow stone bridge above a chasm", visualEntries: [.image],
                visualTokensRefPack: 289, visualTokensRefMod: 1024
            ),
            ReferenceAssetFixtures.makeAsset(
                in: root, slug: "rain-voice", name: "Rain Voice", role: .audio,
                description: "Clear determined voice", visualEntries: [],
                visualTokensRefPack: 0, visualTokensRefMod: 0, includeAudio: true, audioTokens: 240
            ),
        ]

        // Repeat `violet` across entities + shot, and place video/audio before image packs to prove native ordering.
        let map = ReferenceAssetCatalog.buildMap(
            bindings: [
                ("violet", "ent_1"), ("violet", "ent_2"), ("flight-swoop", nil),
                ("tairn", "ent_dragon"), ("alloy-dagger", nil), ("parapet", nil),
                ("violet", nil), ("rain-voice", nil), ("unbuilt-slug", nil),
            ],
            catalog: catalog
        )

        #expect(map.assets.map(\.slug) == ["violet", "flight-swoop", "tairn", "alloy-dagger", "parapet", "rain-voice"])
        #expect(map.missingSlugs == ["unbuilt-slug"])
        #expect(map.pictureCount == 6 && map.videoCount == 1 && map.audioCount == 2)
        #expect(map.visualTokensRefPack == 578 + 1400 + 600 + 289 + 289)
        #expect(map.audioTokens == 320 + 240 && map.allowRawPromptRequired)

        let violetGroup = try #require(map.groups.first { $0.slug == "violet" && $0.role == .character })
        #expect(violetGroup.roleID == 1 && violetGroup.subjectID == 1 && violetGroup.subjectTag == "<Subject 1>")
        #expect(violetGroup.tags == ["<Picture 1>", "<Picture 2>"] && violetGroup.entityIDs == ["ent_1", "ent_2"])

        let violetAudio = try #require(map.groups.first { $0.slug == "violet" && $0.role == .audio })
        #expect(violetAudio.roleID == 1 && violetAudio.subjectID == nil && violetAudio.tags == ["<Audio 1>"])

        let motionGroup = try #require(map.groups.first { $0.slug == "flight-swoop" })
        #expect(motionGroup.roleID == 1 && motionGroup.tags == ["<Video 1>"])

        // Dragon (`subject`) shares SUBJECT_ROLES namespace with `character` -> roleID == subjectID == 2.
        let tairnGroup = try #require(map.groups.first { $0.slug == "tairn" })
        #expect(tairnGroup.roleID == 2 && tairnGroup.subjectID == 2 && tairnGroup.subjectTag == "<Subject 2>")
        #expect(tairnGroup.tags == ["<Picture 3>", "<Picture 4>"])

        // Item shares SUBJECT_ROLES namespace -> roleID == 1 (<Item 1>), subjectID == 3 (<Subject 3>).
        let daggerGroup = try #require(map.groups.first { $0.slug == "alloy-dagger" })
        #expect(daggerGroup.roleID == 1 && daggerGroup.subjectID == 3 && daggerGroup.subjectTag == "<Subject 3>")
        #expect(daggerGroup.tags == ["<Picture 5>"])

        let parapetGroup = try #require(map.groups.first { $0.slug == "parapet" })
        #expect(parapetGroup.roleID == 1 && parapetGroup.subjectID == nil && parapetGroup.tags == ["<Picture 6>"])

        let rainAudio = try #require(map.groups.first { $0.slug == "rain-voice" })
        #expect(rainAudio.roleID == 2 && rainAudio.tags == ["<Audio 2>"])
    }

    @Test func referencePromptEmitsSixSectionsRequiresRawPromptAndDetectsBrokenTags() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let violet = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "violet", name: "Violet", role: .character,
            description: "Young woman with dark hair silver-tipped at the ends.",
            visualEntries: [.image, .image], visualTokensRefPack: 578, visualTokensRefMod: 2048
        )
        let tairn = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "tairn", name: "Tairn", role: .subject,
            description: "Massive obsidian-black dragon with golden eyes.",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 1024
        )
        let parapet = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "parapet", name: "Parapet", role: .location,
            description: "Wind-swept narrow stone bridge in heavy rain.",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 1024
        )

        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "violet"
        scene.entities[1].referenceAssetSlug = "tairn"
        scene.shots[0].referenceAssetSlugs = ["parapet", "violet"]
        scene.shots[0].notes.sound = "Violet shouts, \"Hold steady!\" over howling wind and rain."
        scene.shots[0].notes.music = "Low brass and pulsing strings swell beneath the storm."

        let map = ReferenceAssetCatalog.resolve(scene: scene, shot: scene.shots[0], catalog: [violet, tairn, parapet])
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(), referenceMap: map
        )
        let prompt = ShotPromptCompiler.assembleReference(facts, sections: [
            ReferencePromptTemplate.subjectDefinitions(facts.references),
            "[reference generation] <Subject 1> and <Subject 2> meet on <Picture 4>.",
            ReferencePromptTemplate.retentionAnalysis(facts.references),
            "<Subject 1> and <Subject 2> hold steady on the bridge shown in <Picture 4>.",
            "Violet shouts, \"Hold steady!\" over howling wind and rain.",
            "Low brass and pulsing strings swell beneath the storm.",
        ], writtenBy: "test-model")
        #expect(prompt.sections.map(\.key) == [
            "subject_definitions", "summary", "retention_analysis",
            "detailed_description", "overall_soundscape", "non_diegetic_music",
        ])
        #expect(ShotPromptCompiler.requiresRawPrompt(prompt, facts: facts))
        #expect(prompt.text.contains("<Subject 1>") && prompt.text.contains("<Picture 1> and <Picture 2>"))
        #expect(prompt.text.contains("Young woman with dark hair silver-tipped at the ends."))
        #expect(prompt.text.contains("<Subject 2> is one subject shown in <Picture 3>. Massive obsidian-black dragon"))
        #expect(prompt.text.contains("<Picture 4> defines the location"))
        #expect(prompt.text.contains("Hold steady!") && prompt.text.contains("Low brass and pulsing strings"))
        #expect(!prompt.text.contains("No dialogue.") && !prompt.text.contains("No music is requested."))
        #expect(ShotPromptCompiler.problems(prompt, scene: scene, referenceMap: map) == [])

        var broken = prompt
        broken.text += "\n<Subject 9> meets <Picture 99> while <Video 1> and <Audio 1> play."
            + " Also <Character 1> visits <Location 1> in <Outfit 1>"
            + " holding <Item 1> with <Motion 1>, <Style 1>, <Picture N>."
        let tagProblems = ShotPromptCompiler.problems(broken, scene: scene, referenceMap: map)
        #expect(tagProblems.contains { $0.contains("<Subject 9>") })
        #expect(tagProblems.contains { $0.contains("<Picture 99>") })
        #expect(tagProblems.contains { $0.contains("<Video 1>") })
        #expect(tagProblems.contains { $0.contains("<Audio 1>") })
        for alias in [
            "<Character 1>",
            "<Location 1>",
            "<Outfit 1>",
            "<Item 1>",
            "<Motion 1>",
            "<Style 1>",
            "<Picture N>",
        ] {
            #expect(tagProblems.contains { $0.contains(alias) && $0.contains("Allow Raw Prompt") }, "missing \(alias)")
        }

        // Standard FL2VA prompt without references does NOT require raw prompt and triggers zero tag errors.
        let plainScene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let plainFacts = try ShotPromptCompiler.facts(
            scene: plainScene, shotID: plainScene.shots[0].id, catalog: ContentCatalog.bundled()
        )
        let plainPrompt = ShotPromptCompiler.assemble(
            plainFacts,
            sections: ["[Shot 1] The man walks toward the woman.", "Footsteps.", "N/A"],
            writtenBy: "test-model"
        )
        #expect(!ShotPromptCompiler.requiresRawPrompt(plainPrompt, facts: plainFacts))
        #expect(ShotPromptCompiler.problems(plainPrompt, scene: plainScene, referenceMap: nil) == [])
    }

    @Test func modelWrittenReferencePromptUsesSixSectionsAndValidatesTags() async throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let violet = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "violet", name: "Violet", role: .character,
            description: "Silver-tipped dark hair.", visualEntries: [.image],
            visualTokensRefPack: 289, visualTokensRefMod: 1024
        )
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.entities[0].referenceAssetSlug = "violet"
        let map = ReferenceAssetCatalog.resolve(scene: scene, shot: scene.shots[0], catalog: [violet])
        let facts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: ContentCatalog.bundled(), referenceMap: map
        )
        let reply = """
        {"subject_definitions": "<Subject 1> is shown in <Picture 1>. Silver-tipped dark hair.",
         "summary": "<Subject 1> crosses the courtyard.",
         "retention_analysis": "<Subject 1>: preserve facial features and silver-tipped hair.",
         "detailed_description": "<Subject 1> walks steadily forward while the camera pushes in.",
         "overall_soundscape": "Violet murmurs, \\"Almost there.\\" over steady footsteps.",
         "non_diegetic_music": "Soft cello drone."}
        """
        let written = try await ShotPromptCompiler.write(
            facts,
            endpoint: ResolvedEndpoint(client: StubReferencePromptClient(reply: reply))
        )
        #expect(written.sections.map(\.key) == [
            "subject_definitions", "summary", "retention_analysis",
            "detailed_description", "overall_soundscape", "non_diegetic_music",
        ])
        #expect(ShotPromptCompiler.requiresRawPrompt(written, facts: facts))
        #expect(ShotPromptCompiler.problems(written, scene: scene, referenceMap: map) == [])
    }

    @Test func catalogRejectsSymlinksEscapingReferenceRootAndDeletedArtifacts() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        let outside = try ReferenceAssetFixtures.makeScratchFolder()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let secret = outside.appendingPathComponent("secret.safetensors")
        try ReferenceAssetFixtures.writeValidSafetensors(to: secret)

        // Blocker #4: symlinked artifact inside a build dir pointing outside must be rejected.
        let escapedBuild = root.appendingPathComponent("escaped/20261130-120000", isDirectory: true)
        let refpackDir = escapedBuild.appendingPathComponent("refpack", isDirectory: true)
        try FileManager.default.createDirectory(at: refpackDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: refpackDir.appendingPathComponent("escaped.safetensors"), withDestinationURL: secret
        )
        let escapedReceipt = ReferenceAssetReceipt(
            slug: "escaped", name: "Escaped", role: .character, visualTokensRefPack: 289,
            artifacts: [ReferenceAssetArtifact(kind: .refpackVisual, path: "refpack/escaped.safetensors")]
        )
        try JSONEncoder().encode(escapedReceipt).write(to: escapedBuild.appendingPathComponent("receipt.json"))
        #expect(ReferenceAssetCatalog.scan(in: root).isEmpty)

        // Blocker #5: deleting refpack visual on disk leaves only refmod (no dangling <Subject>/<Picture> tags).
        let violet = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "violet", name: "Violet", role: .character, description: "Silver-tipped dark hair",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 1024, includeRefMod: true
        )
        try FileManager.default
            .removeItem(at: violet.buildDirectory.appendingPathComponent("refpack/violet.safetensors"))
        let partialMap = ReferenceAssetCatalog.buildMap(bindings: [("violet", "ent_1")], catalog: [violet])
        #expect(partialMap.groups.isEmpty && partialMap.pictureCount == 0 && !partialMap.allowRawPromptRequired)
        #expect(partialMap.assets.first?.refpackVisualPath == nil)
        #expect(partialMap.assets.first?.refmodPath == "references/refmod/violet.safetensors")
        #expect(partialMap.totalTokensRefPack == 0 && partialMap.totalTokensRefMod == 1024)

        // Deleting remaining refmod artifact causes buildMap to classify slug as missing.
        try FileManager.default
            .removeItem(at: violet.buildDirectory.appendingPathComponent("refmod/violet.safetensors"))
        let goneMap = ReferenceAssetCatalog.buildMap(bindings: [("violet", "ent_1")], catalog: [violet])
        #expect(goneMap.assets.isEmpty && goneMap.groups.isEmpty && goneMap.missingSlugs == ["violet"])
    }

    @Test func audioOnlyRefModAndCollidingSlugsComputeAccurateTokensAndPaths() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let audioRefMod = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "voice-mod", name: "Voice Mod", role: .audio, description: "Whispered voice",
            visualEntries: [], visualTokensRefPack: 0, visualTokensRefMod: 0,
            includeAudio: false, audioTokens: 400, includeRefMod: true, refmodEntryKindsOverride: [.audio]
        )
        let audioMap = ReferenceAssetCatalog.buildMap(bindings: [("voice-mod", nil)], catalog: [audioRefMod])
        #expect(audioMap.totalTokensRefPack == 0 && audioMap.totalTokensRefMod == 400)

        let foo = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "foo", name: "Foo", role: .character, description: "Hero",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 4900,
            includeAudio: true, audioTokens: 320, includeRefMod: true
        )
        let fooAudio = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "foo-audio", name: "Foo Audio Visual", role: .location, description: "Room",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 0
        )
        let fooDotAudio = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "foo.audio", name: "Foo Dot Audio", role: .item, description: "Relic",
            visualEntries: [.image], visualTokensRefPack: 289, visualTokensRefMod: 0
        )
        let map = ReferenceAssetCatalog.buildMap(
            bindings: [("foo", "e1"), ("foo-audio", nil), ("foo.audio", nil)],
            catalog: [foo, fooAudio, fooDotAudio]
        )
        let refpackPaths = map.groups.compactMap(\.packagePath)
        #expect(Set(refpackPaths).count == 4, "colliding package paths: \(refpackPaths)")
        #expect(refpackPaths == [
            "references/refpack/foo.safetensors",
            "references/refpack/foo.audio.safetensors",
            "references/refpack/foo-audio.safetensors",
            "references/refpack/foo.audio-2.safetensors",
        ])
        #expect(map.totalTokensRefMod == 5220)
    }

    @Test func exportedNamesRemainDistinctOnCaseInsensitiveVolumes() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let assets = try ["Hero", "hero"].enumerated().map { index, slug in
            try ReferenceAssetFixtures.makeAsset(
                in: root.appendingPathComponent(String(index)), slug: slug, name: slug, role: .character,
                description: "", visualEntries: [.image], visualTokensRefPack: 20, visualTokensRefMod: 0
            )
        }
        let map = ReferenceAssetCatalog.buildMap(bindings: [("Hero", nil), ("hero", nil)], catalog: assets)
        #expect(map.assets.compactMap(\.refpackVisualPath) == [
            "references/refpack/Hero.safetensors", "references/refpack/hero-2.safetensors",
        ])
    }

    @Test func builtRefModCountsItsOwnCappedAudioNotTheRefPackAudio() throws {
        let root = try ReferenceAssetFixtures.makeScratchFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        // 65 s of audio: RefPack keeps all of it (5200 tokens), RefMod is capped at 30 s (2400).
        let voice = try ReferenceAssetFixtures.makeAsset(
            in: root, slug: "long-voice", name: "Long Voice", role: .audio, description: "Narration",
            visualEntries: [], visualTokensRefPack: 0, visualTokensRefMod: 0,
            includeAudio: true, audioTokens: 5200, includeRefMod: true,
            refmodEntryKindsOverride: [.audio], refmodAudioTokens: 2400
        )
        #expect(voice.totalTokensRefMod == 2400)
        #expect(voice.totalTokensRefPack == 5200)
        let map = ReferenceAssetCatalog.buildMap(bindings: [("long-voice", nil)], catalog: [voice])
        #expect(map.totalTokensRefMod == 2400)
        #expect(map.totalTokensRefMod <= ReferenceAssetCatalog.refModTokenLimit)
    }
}

enum ReferenceAssetFixtures {
    static func makeScratchFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shots-refassets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func writeValidSafetensors(to url: URL, metadata: [String: String] = [:]) throws {
        // 1 * 2 * 1 * 1 * 2 = 4 F16 elements = 8 bytes exact payload.
        var header: [String: Any] = [
            "references.0.latent": ["dtype": "F16", "shape": [1, 2, 1, 1, 2], "data_offsets": [0, 8]],
        ]
        if !metadata.isEmpty { header["__metadata__"] = metadata }
        let headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        var fileData = Data()
        var length = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &length) { fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(Data(repeating: 0, count: 8))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileData.write(to: url, options: .atomic)
    }

    static func writeBuiltAsset(in buildDir: URL, receipt: ReferenceAssetReceipt) throws {
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        for artifact in receipt.artifacts {
            try writeValidSafetensors(to: buildDir.appendingPathComponent(artifact.path))
        }
        try JSONEncoder().encode(receipt).write(to: buildDir.appendingPathComponent("receipt.json"), options: .atomic)
    }

    static func makeAsset(
        in refFolder: URL,
        slug: String,
        name: String,
        role: ReferenceAssetRole,
        description: String,
        visualEntries: [ReferenceMediaKind],
        visualTokensRefPack: Int,
        visualTokensRefMod: Int,
        includeAudio: Bool = false,
        audioTokens: Int = 0,
        includeRefMod: Bool = false,
        refmodEntryKindsOverride: [ReferenceMediaKind]? = nil,
        refmodAudioTokens: Int? = nil
    ) throws -> ReferenceAssetRecord {
        let buildDir = refFolder
            .appendingPathComponent(slug, isDirectory: true)
            .appendingPathComponent("20261130-120000", isDirectory: true)
        var artifacts: [ReferenceAssetArtifact] = []
        if !visualEntries.isEmpty {
            artifacts.append(ReferenceAssetArtifact(
                kind: .refpackVisual, path: "refpack/\(slug).safetensors", format: "bexplains.refpack",
                formatVersion: 1, target: visualEntries.contains(.video) ? "h3_video" : "h3",
                entryCount: visualEntries.count, entryKinds: visualEntries, tokens: visualTokensRefPack
            ))
        }
        if includeAudio {
            artifacts.append(ReferenceAssetArtifact(
                kind: .refpackAudio, path: "refpack/\(slug)-audio.safetensors", format: "bexplains.refpack",
                formatVersion: 1, target: "h3_video", entryCount: 1, entryKinds: [.audio], tokens: audioTokens
            ))
        }
        if includeRefMod {
            let kinds = refmodEntryKindsOverride ?? (visualEntries + (includeAudio ? [.audio] : []))
            artifacts.append(ReferenceAssetArtifact(
                kind: .refmod, path: "refmod/\(slug).safetensors", format: "minimax_h3_refmod",
                formatVersion: 5, target: "minimax-h3",
                entryCount: max(1, kinds.count),
                entryKinds: kinds,
                tokens: visualTokensRefMod + (kinds.contains(.audio) ? refmodAudioTokens ?? audioTokens : 0)
            ))
        }
        let receipt = ReferenceAssetReceipt(
            slug: slug, name: name, role: role, description: description,
            visualTokensRefPack: visualTokensRefPack, visualTokensRefMod: visualTokensRefMod,
            audioTokens: audioTokens, artifacts: artifacts, createdAt: "2026-11-30T12:00:00Z"
        )
        try writeBuiltAsset(in: buildDir, receipt: receipt)
        return ReferenceAssetRecord(receipt: receipt, buildDirectory: buildDir)
    }
}

private struct StubReferencePromptClient: ModelClient {
    let requestedModel = "fake-h3-ref-model"
    let reply: String

    func request(
        instructions: String,
        messages: [ChatMessage],
        output: OutputRequest,
        settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        ModelReply(text: reply, servedModel: nil)
    }
}
