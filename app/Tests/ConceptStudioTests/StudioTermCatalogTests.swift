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

    @Test func displayOrdersAreGloballyUniqueAndContiguousAcrossCatalogs() {
        let allEntries = StudioGlossaryCatalog.allEntries
        let orders = allEntries.map(\.displayOrder)
        #expect(Set(orders).count == allEntries.count)
        #expect(orders == Array(1 ... allEntries.count))
        #expect(StudioGlossaryCatalog.supplied.entries.last?.displayOrder == 178)
        #expect(StudioGlossaryCatalog.operations.first?.displayOrder == 179)
    }

    @Test func exposedStaticConstantsAndContextHelpResolveCleanly() {
        let exposed: [StudioTerm] = [
            .promptAdherence, .conceptLeakage, .likeness, .style, .comparisonGrid, .samplingSteps,
            .mask, .upscaling, .duplicates, .augmentation, .crop, .bucketing, .captionDropout,
            .gradientCheckpointing, .optimizer, .learningRateSchedule, .warmup, .regularization, .safetensors,
            .shotsWorkspace, .shotsScene, .shotsShot, .shotsBlocking, .shotsMark, .shotsHold,
            .shotsGait, .shotsGuideFrame, .shotsPackage, .shotsFrameGrid, .shotsCanvas,
            .shotsLookThrough, .shotsAimLock,
            .seedVR2, .sface, .vgg19StyleSimilarity, .capQwen, .tensorBoard, .trainingAdapter,
            .secureVsCommunityCloud, .podDisk, .vllm, .trainer, .gatedModel, .spatialSymmetries,
            .trainAudio, .captionSkill, .sshPublicKey, .logfireDiagnostics, .exposureEV,
        ]
        #expect(Set(exposed).count == exposed.count)
        for term in exposed {
            #expect(StudioTerm(rawValue: term.rawValue) == term)
            #expect(!term.title.isEmpty)
            #expect(!term.definition.isEmpty)
            #expect(!term.technicalDefinition.isEmpty)
        }
        #expect(StudioContextHelp.shotsTerms.count == 13)
        #expect(Set(StudioContextHelp.shotsTerms).count == 13)
        #expect(StudioContextHelp.shotsTerms.allSatisfy { $0.rawValue.hasPrefix("shots-") })
        #expect(Set([StudioTerm.duplicates, .upscaling, .mask]).isSubset(of: Set(StudioStep.images.definitionTerms)))
        #expect(
            Set([StudioTerm.keychain, .cloudGPU, .gatedModel]).isSubset(of: Set(StudioStep.publish.definitionTerms))
        )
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
}
