import Foundation

struct GlossaryEntry: Decodable, Sendable {
    let id: String
    let term: String
    let sectionId: String
    let aliases: [String]
    let plainLanguage: String
    let goodStuff: String
    let relatedTerms: [String]
    let sourceIds: [String]
    let definitionScope: String
    let displayOrder: Int
}

struct GlossarySection: Decodable, Identifiable, Sendable {
    let id: String
    let title: String
    let description: String
}

struct GlossarySource: Decodable, Identifiable, Sendable {
    let id: String
    let title: String
    let url: URL
}

/// Supplied educational wording is preserved; separate entries explain operations specific to this app.
struct StudioGlossaryCatalog: Decodable, Sendable {
    struct ModeLabels: Decodable, Sendable {
        let plainLanguage: String
        let goodStuff: String
    }

    let entryCount: Int
    let modeLabels: ModeLabels
    let scopeNote: String
    let sourceNote: String
    let aliasNote: String
    let sections: [GlossarySection]
    let entries: [GlossaryEntry]
    let sources: [GlossarySource]

    static let supplied: StudioGlossaryCatalog = decode("concept-studio-glossary")
    static let operations: [GlossaryEntry] = decode("conceptstudio-operations")
    static let allEntries = supplied.entries + operations
    static let byID = Dictionary(uniqueKeysWithValues: allEntries.map { ($0.id, $0) })
    static let allSections = supplied.sections + [GlossarySection(
        id: "concept-types", title: "Concept types",
        description: "What each kind of concept teaches the model, and how its captions and mapping work."
    ), GlossarySection(
        id: "using-conceptstudio", title: "Using ConceptStudio",
        description: "Accounts, project settings and cloud GPUs in this application."
    )]

    private static func decode<T: Decodable>(_ name: String) -> T {
        guard let url = Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Glossary") else {
            preconditionFailure("Missing bundled glossary: \(name)")
        }
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(T.self, from: Data(contentsOf: url))
        } catch {
            preconditionFailure("Invalid bundled glossary \(name): \(error)")
        }
    }
}

struct StudioTerm: RawRepresentable, Hashable, Identifiable, CaseIterable, Sendable {
    let rawValue: String

    init?(rawValue: String) {
        guard StudioGlossaryCatalog.byID[rawValue] != nil else { return nil }
        self.rawValue = rawValue
    }

    private init(_ id: String) {
        rawValue = id
    }

    static let train = Self("training")
    static let diffusionModels = Self("diffusion-model")
    static let baseModel = Self("base-model")
    static let concept = Self("concept")
    static let trainingData = Self("dataset")
    static let caption = Self("caption")
    static let conceptBoundary = Self("concept-boundary")
    static let trigger = Self("trigger-word")
    static let classNoun = Self("class-word")
    static let lora = Self("lora")
    static let mapping = Self("subject-mapping")
    static let locator = Self("locator")
    static let captionFormat = Self("caption-format")
    static let provider = Self("provider")
    static let apiKey = Self("api-key")
    static let keychain = Self("keychain")
    static let gateway = Self("gateway")
    static let reviewer = Self("reviewer")
    static let tokens = Self("token")
    static let thinking = Self("thinking")
    static let structuredOutput = Self("structured-output")
    static let datasetRevision = Self("dataset-revision")
    static let gpu = Self("gpu")
    static let vram = Self("gpu-memory")
    static let cloudGPU = Self("cloud-gpu")
    static let networkStorage = Self("network-storage")
    static let containerImage = Self("container-image")
    static let budget = Self("budget")
    static let checkpoint = Self("checkpoint")
    static let resume = Self("resume-training")
    static let warmStart = Self("warm-start")
    static let seed = Self("seed")
    static let prompt = Self("prompt")
    static let trainingSteps = Self("training-step")
    static let learningRate = Self("learning-rate")
    static let rank = Self("rank")
    static let alpha = Self("alpha")
    static let batchSize = Self("batch-size")
    static let gradientAccumulation = Self("gradient-accumulation")
    static let resolution = Self("resolution")
    static let fps = Self("frame-rate")
    static let loss = Self("loss")
    static let precision = Self("precision")
    static let trainingRecipe = Self("training-recipe")
    static let dataset = Self("dataset")
    static let guidancePreservation = Self("guidance-preservation")
    static let regularizationImages = Self("regularization-images")
    static let priorPreservation = Self("prior-preservation")
    static let representationAlignment = Self("representation-alignment")
    static let personConcept = Self("concept-type-person")
    static let wholePersonConcept = Self("concept-type-whole-person")
    static let characterConcept = Self("concept-type-character")
    static let objectConcept = Self("concept-type-object")
    static let styleConcept = Self("concept-type-style")
    static let motionConcept = Self("concept-type-motion")
    static let customConcept = Self("concept-type-custom")
    static let promptAdherence = Self("prompt-adherence")
    static let conceptLeakage = Self("concept-leakage")
    static let likeness = Self("likeness")
    static let style = Self("style")
    static let comparisonGrid = Self("comparison-grid")
    static let samplingSteps = Self("sampling-steps")
    static let mask = Self("mask")
    static let upscaling = Self("upscaling")
    static let duplicates = Self("duplicates")
    static let augmentation = Self("augmentation")
    static let crop = Self("crop")
    static let bucketing = Self("bucketing")
    static let captionDropout = Self("caption-dropout")
    static let gradientCheckpointing = Self("gradient-checkpointing")
    static let optimizer = Self("optimizer")
    static let learningRateSchedule = Self("learning-rate-schedule")
    static let warmup = Self("warmup")
    static let regularization = Self("regularization")
    static let safetensors = Self("safetensors")
    static let shotsWorkspace = Self("shots-workspace")
    static let shotsScene = Self("shots-scene")
    static let shotsShot = Self("shots-shot")
    static let shotsBlocking = Self("shots-blocking")
    static let shotsMark = Self("shots-mark")
    static let shotsHold = Self("shots-hold")
    static let shotsGait = Self("shots-gait")
    static let shotsGuideFrame = Self("shots-guide-frame")
    static let shotsPackage = Self("shots-package")
    static let shotsFrameGrid = Self("shots-frame-grid")
    static let shotsCanvas = Self("shots-canvas")
    static let shotsLookThrough = Self("shots-look-through")
    static let shotsAimLock = Self("shots-aim-lock")
    static let seedVR2 = Self("seedvr2")
    static let sface = Self("sface")
    static let vgg19StyleSimilarity = Self("vgg19-style-similarity")
    static let capQwen = Self("capqwen")
    static let tensorBoard = Self("tensorboard")
    static let trainingAdapter = Self("training-adapter")
    static let secureVsCommunityCloud = Self("secure-vs-community-cloud")
    static let podDisk = Self("pod-disk")
    static let vllm = Self("vllm")
    static let trainer = Self("trainer")
    static let gatedModel = Self("gated-model")
    static let spatialSymmetries = Self("spatial-symmetries")
    static let trainAudio = Self("train-audio")
    static let captionSkill = Self("caption-skill")
    static let sshPublicKey = Self("ssh-public-key")
    static let logfireDiagnostics = Self("logfire-diagnostics")
    static let exposureEV = Self("exposure-ev")

    static let introductory: [Self] = [
        .train, .diffusionModels, .baseModel, .concept, .trainingData,
        .caption, .conceptBoundary, .trigger, .classNoun, .lora,
    ]
    static let allCases: [Self] = StudioGlossaryCatalog.allEntries.map { Self($0.id) }

    var id: String {
        rawValue
    }

    var entry: GlossaryEntry {
        StudioGlossaryCatalog.byID[rawValue]!
    }

    var title: String {
        entry.term
    }

    var definition: String {
        entry.plainLanguage
    }

    var technicalDefinition: String {
        entry.goodStuff
    }

    var related: [Self] {
        entry.relatedTerms.compactMap(Self.init(rawValue:))
    }

    var sources: [GlossarySource] {
        entry.sourceIds.compactMap { id in StudioGlossaryCatalog.supplied.sources.first { $0.id == id } }
    }

    /// The owner's original introductory prose keeps its wording while linking to canonical terms.
    private static let introductoryNames: [String: Self] = [
        "train": .train, "diffusion models": .diffusionModels, "training data": .trainingData,
        "trigger": .trigger, "class noun": .classNoun,
    ]

    static func matching(_ text: String) -> Self? {
        if let term = introductoryNames[text.lowercased()] { return term }
        return allCases.first { term in
            ([term.title] + term.entry.aliases).contains { $0.localizedCaseInsensitiveCompare(text) == .orderedSame }
        }
    }

    static func search(_ text: String) -> [Self] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func relevance(_ term: Self) -> Int {
            let names = [term.title] + term.entry.aliases + introductoryNames.filter { $0.value == term }.map(\.key)
            if names.contains(where: { $0.localizedCaseInsensitiveCompare(query) == .orderedSame }) { return 0 }
            if names.contains(where: { $0.localizedStandardContains(query) }) { return 1 }
            return 2
        }
        return allCases.filter { term in
            query.isEmpty || relevance(term) < 2
                || [term.definition, term.technicalDefinition, term.rawValue]
                .contains { $0.localizedStandardContains(query) }
        }.sorted {
            let left = query.isEmpty ? 0 : relevance($0)
            let right = query.isEmpty ? 0 : relevance($1)
            return left == right ? $0.title.localizedStandardCompare($1.title) == .orderedAscending : left < right
        }
    }
}

enum GlossaryReadingLevel: String, CaseIterable, Identifiable {
    case plain, technical
    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .plain: StudioGlossaryCatalog.supplied.modeLabels.plainLanguage
        case .technical: StudioGlossaryCatalog.supplied.modeLabels.goodStuff
        }
    }
}
