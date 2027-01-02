import AppKit
import ConceptCore
@testable import ConceptStudio
import Testing

@Suite("Contextual term definitions")
@MainActor
struct StudioTermCatalogTests {
    @Test func searchFindsNamesAndOperationalMeaningWithoutAProject() {
        #expect(StudioTerm.search("  VRAM  ").first == .vram)
        #expect(StudioTerm.search("LoRA").first == .lora)
        #expect(StudioTerm.search("class noun").first == .classNoun)
        #expect(StudioTerm.search("optimization").contains(.checkpoint))
        #expect(StudioTerm.search("resume").contains(.resume))
        #expect(StudioTerm.search("frames per second").contains(.fps))
        #expect(StudioTerm.search("no-such-definition-837").isEmpty)
        #expect(StudioTerm.search(" ").contains(.apiKey))
    }

    @Test func suppliedGlossaryKeepsBothReadingsAliasesAndValidLearningPaths() throws {
        let glossary = StudioGlossaryCatalog.supplied
        #expect(glossary.entryCount == 178)
        #expect(glossary.entries.count == glossary.entryCount)
        #expect(glossary.sections.count == 11)
        #expect(glossary.sources.count == 82)
        let entryIDs = Set(StudioTerm.allCases.map(\.rawValue))
        let sections = Set(StudioGlossaryCatalog.allSections.map(\.id))
        let sources = Set(glossary.sources.map(\.id))
        #expect(entryIDs.count == StudioGlossaryCatalog.allEntries.count)
        for step in StudioStep.allCases {
            #expect(Set(step.definitionTerms).count == step.definitionTerms.count)
        }
        for entry in StudioGlossaryCatalog.allEntries {
            #expect(!entry.plainLanguage.isEmpty && !entry.goodStuff.isEmpty)
            #expect(sections.contains(entry.sectionId))
            #expect(Set(entry.relatedTerms).isSubset(of: entryIDs))
            #expect(Set(entry.sourceIds).isSubset(of: sources))
        }
        #expect(StudioTerm.search("low-rank adaptation").contains(.lora))
        #expect(StudioTerm.search("trigger token").contains(.trigger))
        #expect(StudioTerm.search("α/√r").contains(.alpha))
        #expect(StudioTerm.checkpoint.related.contains(.resume))
        #expect(StudioTerm(rawValue: "not-a-term") == nil)
        let variant = try #require(StudioTerm(rawValue: "model-variant"))
        #expect(variant.entry.definitionScope == "concept_studio")
        #expect(variant.technicalDefinition.contains("checkpoint"))
        #expect(GlossaryReadingLevel.technical.title == "Show me the good stuff")
    }

    @Test func everyConceptCategoryHasItsOwnGlossaryEntry() {
        let terms = TargetConcept.allCases.map(\.term)
        #expect(Set(terms).count == TargetConcept.allCases.count)
        #expect(terms.allSatisfy { $0.entry.sectionId == "concept-types" })
        #expect(TargetConcept.allCases.allSatisfy { $0.term.title == $0.title })
        #expect(StudioTerm.search("character design").first == .characterConcept)
        #expect(StudioTerm.search("facial identity").first == .personConcept)
    }

    @Test func operationalTermsRenderNativeLinksAndDispatchTheirCatalogIdentity() throws {
        let text = "Keep your *API key* in *Keychain*, then choose a *Caption format*."
        let rendered = StudioGlossaryParagraph.attributed(text)
        #expect(rendered.string == "Keep your API key in Keychain, then choose a Caption format.")
        var activated: [StudioTerm] = []
        let coordinator = StudioGlossaryParagraph.Coordinator { activated.append($0) }
        let view = NSTextView()
        var links: [(URL, NSRange)] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
            if let link = value as? URL { links.append((link, range)) }
        }
        #expect(links.count == 3)
        for (url, range) in links {
            let term = try #require(StudioTerm(rawValue: url.lastPathComponent))
            #expect(rendered.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String == term.definition)
            #expect(coordinator.textView(view, clickedOnLink: url, at: range.location))
        }
        #expect(activated == [.apiKey, .keychain, .captionFormat])
        #expect(try !coordinator.textView(view, clickedOnLink: #require(URL(string: "https://example.com")), at: 0))
    }

    @Test func newOperationalTermsAndAliasesAreDirectlySearchable() {
        let checks: [(String, StudioTerm)] = [
            ("SeedVR2", .seedVR2),
            ("SeedVR2 7B", .seedVR2),
            ("SFace", .sface),
            ("VGG19", .vgg19StyleSimilarity),
            ("Gram-feature cosine", .vgg19StyleSimilarity),
            ("CapQwen", .capQwen),
            ("TensorBoard", .tensorBoard),
            ("Circlestone adapter", .trainingAdapter),
            ("Ostris adapter", .trainingAdapter),
            ("Secure Cloud", .secureVsCommunityCloud),
            ("Community Cloud", .secureVsCommunityCloud),
            ("Pod disk", .podDisk),
            ("vLLM", .vllm),
            ("AI Toolkit", .trainer),
            ("musubi-tuner", .trainer),
            ("LTX trainer", .trainer),
            ("Gated model", .gatedModel),
            ("Horizontal flips", .spatialSymmetries),
            ("All eight square symmetries", .spatialSymmetries),
            ("Train audio", .trainAudio),
            ("overall_soundscape", .trainAudio),
            ("Skill folder", .captionSkill),
            ("OpenRouter", .gateway),
            ("Vercel AI Gateway", .gateway),
            ("Pydantic AI Gateway", .gateway),
            ("SSH public key", .sshPublicKey),
            ("rsync", .sshPublicKey),
            ("Logfire", .logfireDiagnostics),
            ("EV", .exposureEV),
        ]
        for (query, expected) in checks {
            #expect(StudioTerm.search(query).first == expected)
        }
    }

    @Test func everyManualGlossaryHeadwordResolvesUnambiguouslyInTheLiveCatalog() throws {
        let manualURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("docs/manual/Manual.md")
        let markdown = try String(contentsOf: manualURL, encoding: .utf8)
        var inGlossary = false
        var headwords: [String] = []
        for line in markdown.components(separatedBy: .newlines) {
            if line == "## Glossary" {
                inGlossary = true
                continue
            }
            guard inGlossary else { continue }
            if line == "---" || line == "[Contents](#contents)" || line.hasPrefix("## ") { break }
            guard line.hasPrefix("**"),
                  let end = line.range(of: "**", range: line.index(line.startIndex, offsetBy: 2) ..< line.endIndex)
            else { continue }
            let after = line[end.upperBound...]
            guard after.first?.isWhitespace == true,
                  !after.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            headwords.append(String(line[line.index(line.startIndex, offsetBy: 2) ..< end.lowerBound]))
        }
        #expect(headwords.count >= 85)
        let uniqueHeadwords = Set(headwords.map { $0.lowercased() })
        #expect(uniqueHeadwords.count == headwords.count)

        var ownersByName: [String: [String]] = [:]
        for entry in StudioGlossaryCatalog.allEntries {
            for name in [entry.term] + entry.aliases {
                let key = name.lowercased()
                var ids = ownersByName[key] ?? []
                if !ids.contains(entry.id) { ids.append(entry.id) }
                ownersByName[key] = ids
            }
        }
        let legacyShared: [String: Set<String>] = [
            "motion": ["motion", "concept-type-motion"],
            "style": ["style", "concept-type-style"],
        ]
        for (name, ids) in ownersByName where ids.count > 1 {
            #expect(Set(ids) == legacyShared[name], "Unexpected duplicate glossary owner for '\(name)': \(ids)")
        }

        for headword in headwords {
            let ids = ownersByName[headword.lowercased()] ?? []
            #expect(ids.count == 1, "Manual glossary term '\(headword)' expected 1 owner, found \(ids)")
            let matched = try #require(StudioTerm.matching(headword), "StudioTerm.matching failed for '\(headword)'")
            #expect(matched.rawValue == ids.first)
        }
    }

    @Test func allThirtyTwoAuditTermsAndAliasesResolveDirectly() {
        let checks: [(String, String)] = [
            ("Access token", "access-token"),
            ("Appearance", "appearance"),
            ("Artifact", "artifact"),
            ("Blockout", "blockout"),
            ("Clip", "clip"),
            ("Dataset", "dataset"),
            ("Denoising", "sampling"),
            ("Distilled model", "distillation"),
            ("Draft", "ltx-draft"),
            ("H3", "minimax-h3"),
            ("Hub", "hub"),
            ("Image to video", "image-to-video"),
            ("Ingredients", "ltx-ingredients"),
            ("INT8", "quantization"),
            ("LTX-2.5", "ltx-25"),
            ("LUFS", "lufs"),
            ("Managed pod", "cloud-gpu"),
            ("Megapixel", "megapixel"),
            ("Placement", "placement"),
            ("Production", "production"),
            ("Ref2VA", "ref2va"),
            ("Reference sheet", "reference-sheet"),
            ("RefPack", "refpack"),
            ("Rendering", "rendering"),
            ("SDR", "sdr"),
            ("Serverless", "serverless"),
            ("Take", "take"),
            ("Text to video", "text-to-video"),
            ("Trim", "trim"),
            ("Verdict", "verdict"),
            ("Worker", "worker"),
            ("World", "world"),
            ("Resizing", "image-resampling"),
            ("Interpolation", "frame-interpolation"),
        ]
        for (query, expected) in checks {
            #expect(StudioTerm.matching(query)?.rawValue == expected, "matching('\(query)')")
            #expect(StudioTerm.search(query).first?.rawValue == expected, "search('\(query)')")
        }
    }

    @Test func frameGridAndUpscalingDefinitionsDistinguishModelsAndOperations() throws {
        let frameGrid = try #require(StudioTerm(rawValue: "shots-frame-grid"))
        let resizing = try #require(StudioTerm(rawValue: "image-resampling"))
        let interpolation = try #require(StudioTerm(rawValue: "frame-interpolation"))
        #expect(frameGrid.definition.contains("MiniMax H3"))
        #expect(frameGrid.definition.contains("17k + 5"))
        #expect(frameGrid.definition.contains("LTX-2.5"))
        #expect(frameGrid.definition.contains("8k + 1"))
        #expect(frameGrid.definition.contains("993"))
        #expect(frameGrid.technicalDefinition.contains("209, 345, 481, 617, 753 and 889"))

        #expect(StudioTerm.upscaling.definition.contains("reconstruct detail"))
        #expect(StudioTerm.upscaling.definition.contains("2×"))
        #expect(StudioTerm.upscaling.definition.contains("Resizing"))
        #expect(StudioTerm.upscaling.definition.contains("Interpolation"))
        #expect(StudioTerm.upscaling.technicalDefinition.contains("super-resolution"))
        #expect(StudioTerm.upscaling.related.contains(resizing))
        #expect(StudioTerm.upscaling.related.contains(interpolation))
        #expect(resizing.technicalDefinition.contains("bilinear"))
        #expect(interpolation.technicalDefinition.contains("intermediate temporal positions"))
    }
}
