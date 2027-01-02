import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

enum ShotRecipe: String, Codable {
    case clip, longTake

    var title: String {
        self == .clip ? "Clip" : "Long take"
    }

    static let clipLimit = 15.0
}

struct ShotRoute: Codable, Equatable, Identifiable {
    enum Method: String, Codable, CaseIterable {
        case refpack, adapter, textOnly

        var title: String {
            switch self {
            case .refpack: "RefPack"
            case .adapter: "Adapter"
            case .textOnly: "Text only"
            }
        }
    }

    var id: String {
        slug
    }

    static func checkpointTitle(_ path: String) -> String {
        RunArtifacts.checkpointStep(in: path).map { "Step \($0)" } ?? "Saved checkpoint"
    }

    var slug: String
    var method: Method = .refpack
    var strength: Double = 1
    var buildID: String?
    var runID: String?
    var checkpoint: String?
    var importedAdapterID: UUID?
    /// What this shot does with the asset's clip. Nil follows its movement, as it did before there was a choice.
    var videoUse: ShotVideoReference.Use?
    /// The character wearing this outfit in this shot.
    fileprivate(set) var wornBy: String?

    init(
        slug: String,
        method: Method = .refpack,
        strength: Double = 1,
        buildID: String? = nil,
        runID: String? = nil,
        checkpoint: String? = nil,
        importedAdapterID: UUID? = nil,
        videoUse: ShotVideoReference.Use? = nil,
        wornBy: String? = nil
    ) {
        self.slug = slug
        self.method = method
        self.strength = strength
        self.buildID = buildID
        self.runID = runID
        self.checkpoint = checkpoint
        self.importedAdapterID = importedAdapterID
        self.videoUse = videoUse
        self.wornBy = wornBy
    }

    func worn(by person: String?) -> Self {
        var route = self
        route.wornBy = person
        return route
    }

    private enum CodingKeys: String, CodingKey {
        case slug, method, strength, buildID, runID, checkpoint, wornBy, importedAdapterID, videoUse
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        slug = try box.decode(String.self, forKey: .slug)
        method = try box.decodeIfPresent(Method.self, forKey: .method) ?? .refpack
        strength = try box.decodeIfPresent(Double.self, forKey: .strength) ?? 1
        buildID = try box.decodeIfPresent(String.self, forKey: .buildID)
        videoUse = try box.decodeIfPresent(ShotVideoReference.Use.self, forKey: .videoUse)
        runID = try box.decodeIfPresent(String.self, forKey: .runID)
        checkpoint = try box.decodeIfPresent(String.self, forKey: .checkpoint)
        importedAdapterID = try box.decodeIfPresent(UUID.self, forKey: .importedAdapterID)
        wornBy = try box.decodeIfPresent(String.self, forKey: .wornBy)
    }
}

struct ShotPlan: Codable, Equatable {
    enum ServerlessQuality: String, Codable { case automatic, maximum }
    var serverlessQuality: ServerlessQuality?
    static let currentVersion = 5
    var version = Self.currentVersion
    // nil follows the current Blockout draft. An empty string is an intentional edit.
    var writtenShot: String?
    var routes: [ShotRoute] = []
    /// ConceptStudio 1.3 left this while it saved a shot's assets: shots.json alone says whether the route is active.
    /// Consumed on load, and nothing writes it any more.
    var routeIfAssigned: String?
    var runName: String?
    // An edit shifts the next render ordinal. Later queued renders advance it automatically.
    var runNumberOffset: Int?
    var namedAspect: ShotAspect?
    var fixedSeed: Int?
    // Distinguishes explicit requests either side of 15 s that land on the same H3 grid point.
    var requestedSeconds: Double?
    /// Follow uses pose unless the director chose projected boxes.
    var restyle: RestyleSource?
    var fullScene: Bool?
    var blockingGuide: BlockingGuide?
    var branches: Set<H3CockpitGraph.Branch> = [.manualPrompts, .sparseAttention, .feta, .nag, .generationPreview]
    // Absent sources mean None.
    // Set them through setSource(_:for:). Plain vars keep the memberwise initializer internal on every compiler.
    var firstFrameSource: ShotFrameSource?
    var lastFrameSource: ShotFrameSource?
    var timedGuide: ShotAnchor?
    /// First frame of each later beat in an H3 long take. Beat one always starts at zero.
    var h3BeatStarts: [Int]?
    /// When true on an LTX-2.5 shot without a last key, render one single-stage draft without latent 2× refine.
    var ltxDraftOnly: Bool?
    var ingredients: LTXIngredients.Wording?
    var controls: [String: JSONValue] = [Self.style.fieldID: .string(ShotStyle.photorealistic.tag)]

    /// Keeps or drops the route an interrupted edit in 1.3 left open, as the shot's asset list decides.
    mutating func settleAssignment(for shot: Shot) {
        guard let slug = routeIfAssigned else { return }
        if !shot.referenceAssetSlugs.contains(slug) { routes.removeAll { $0.slug == slug } }
        routeIfAssigned = nil
    }

    func runNumber(after takes: [TakeRecord]) -> Int {
        let ordinal = Self.renderOrdinal(after: takes)
        return max(1, ordinal + min(runNumberOffset ?? 0, Int.max - ordinal))
    }

    mutating func setRunNumber(_ number: Int, after takes: [TakeRecord]) {
        runNumberOffset = max(1, number) - Self.renderOrdinal(after: takes)
    }

    private static func renderOrdinal(after takes: [TakeRecord]) -> Int {
        takes.count(where: { $0.origin == "render" }) + 1
    }

    func source(for endpoint: ShotFrameEndpoint) -> ShotFrameSource {
        (endpoint == .first ? firstFrameSource : lastFrameSource) ?? .none
    }

    mutating func setSource(_ source: ShotFrameSource, for endpoint: ShotFrameEndpoint) {
        guard source != self.source(for: endpoint), endpoint == .first || source != .previousShot else { return }
        let value: ShotFrameSource? = source == .none ? nil : source
        switch endpoint {
        case .first: firstFrameSource = value
        case .last: lastFrameSource = value
        }
    }

    var renderBranches: Set<H3CockpitGraph.Branch> {
        branches.union(restyle == nil ? [] : [.controlVideo])
            .union(ShotFrameEndpoint.allCases.filter { source(for: $0) != .none }.map(\.branch))
    }

    func resolvingBlocking(for shot: Shot, in scene: PrevisScene) -> ShotPlan {
        guard branches.contains(.controlVideo), !shot.hasBlocking(in: scene) else { return self }
        var plan = self
        plan.branches.remove(.controlVideo)
        return plan
    }

    func outfit(wornBy character: String) -> String? {
        routes.first { $0.wornBy == character }?.slug
    }

    mutating func assignOutfit(_ outfit: String?, to character: String, assets: [ProductionAsset]) {
        guard routes.contains(where: { $0.slug == character }),
              assets.contains(where: { $0.slug == character && $0.role == .character }) else { return }
        if let outfit {
            guard let index = routes.firstIndex(where: { $0.slug == outfit }),
                  assets.contains(where: { $0.slug == outfit && $0.role == .outfit }) else { return }
            routes[index].wornBy = character
        }
        for index in routes.indices where routes[index].wornBy == character && routes[index].slug != outfit {
            routes[index].wornBy = nil
        }
    }

    static let style = H3CockpitFieldAddress(node: "35", input: "style")

    var stylePreset: ShotStyle? {
        get { ShotStyle.allCases.first { $0.tag == controls[Self.style.fieldID]?.stringValue } }
        set { controls[Self.style.fieldID] = newValue.map { .string($0.tag) } }
    }

    static let megapixels = H3CockpitFieldAddress(node: "18", input: "aspect_ratio.megapixels")
    static let speed = H3CockpitFieldAddress(node: "49", input: "preset")
    static let steps = H3CockpitFieldAddress(node: "49", input: "preset.steps")

    /// Setup's speeds. Custom belongs to Advanced, where its steps are typed.
    static var speeds: [String] {
        (catalog?.fields.first { $0.address == speed }?.options ?? []).filter { $0 != "Custom" }
    }

    static let sampler = H3CockpitFieldAddress(node: "49", input: "preset.sampler")
    static let refineDenoise = H3CockpitFieldAddress(node: "49", input: "preset.refine_denoise")

    var overrides: H3CockpitGraph.Overrides {
        get {
            Dictionary(uniqueKeysWithValues: controls.compactMap { key, value in
                let parts = key.split(separator: ".", maxSplits: 1)
                guard parts.count == 2 else { return nil }
                return (H3CockpitFieldAddress(node: String(parts[0]), input: String(parts[1])), value)
            })
        }
        set { controls = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.fieldID, $0.value) }) }
    }

    static func graph() throws -> H3CockpitGraph {
        try .bundled()
    }

    static let maximumSeconds = ShotRenderModel.h3.maximumShotSeconds

    static func frameCount(seconds: Double, model: ShotRenderModel = .h3) -> Int {
        guard seconds.isFinite else { return model.snap(FrameGrid.defaultFrameCount) }
        return model.snap(FrameGrid.frame(atTime: min(model.maximumShotSeconds, max(0, seconds))) + 1)
    }

    func duration(for shot: Shot) -> Double {
        if let requestedSeconds,
           Self.frameCount(seconds: requestedSeconds, model: shot.model) == shot.frameCount { return requestedSeconds }
        if shot.model == .ltx25 { return shot.duration }
        if shot.frameCount == Self.frameCount(seconds: ShotRecipe.clipLimit) { return ShotRecipe.clipLimit }
        if shot.frameCount == Self.frameCount(seconds: Self.maximumSeconds) { return Self.maximumSeconds }
        return shot.duration
    }

    func recipe(for shot: Shot) -> ShotRecipe {
        shot.model == .ltx25 || duration(for: shot) <= ShotRecipe.clipLimit ? .clip : .longTake
    }

    static let durationError = "Set Duration to more than 0 and at most 60 seconds."

    static func durationError(for shot: Shot) -> String {
        shot.model == .ltx25
            ? "Shorten this LTX shot to \(shot.model.maxFrames) frames or fewer to fit the audio track."
            : durationError
    }

    func hasValidDuration(for shot: Shot) -> Bool {
        if shot.model == .ltx25 {
            return shot.model.isValid(shot.frameCount) && shot.frameCount <= shot.model.maxFrames
        }
        let seconds = duration(for: shot)
        return seconds > 0 && seconds <= Self.maximumSeconds && FrameGrid.isValid(shot.frameCount)
            && shot.frameCount <= Self.frameCount(seconds: Self.maximumSeconds)
    }

    static func suggested(for shot: Shot, in scene: PrevisScene? = nil) -> Self {
        var plan = Self()
        if shot.prompt != nil {
            // An existing Blockout-only shot may never have saved a plan.
            plan.stylePreset = nil
        }
        if shot.prompt != nil || shot.hasBlocking(in: scene) {
            for endpoint in ShotFrameEndpoint.allCases {
                plan.setSource(.blockout, for: endpoint)
            }
        }
        if !shot.guideFrames.isEmpty { plan.branches.insert(.controlVideo) }
        plan.namedAspect = ShotAspect.named(startingWith: shot.canvas)
        return plan
    }

    static let catalog = try? H3CockpitCatalog.load()
    static let advancedFields: [H3CockpitField] = catalog?.fields.filter { field in
        allowedBranches.contains(where: { $0.rawValue == field.id })
            || field.address.map(isAdvanced) == true
    } ?? []

    /// Generation branches the plan can select. The recipe owns the prompt path.
    static let allowedBranches: Set<H3CockpitGraph.Branch> = [
        .sparseAttention, .sageAttention, .flexAttention, .feta, .nag, .int8Backend, .generationPreview,
        .startFrame, .endFrame, .controlVideo,
    ]

    private static func isAdvanced(_ address: H3CockpitFieldAddress) -> Bool {
        switch address.node {
        case "35": ["style", "music", "soundscape", "negative", "reference_sections"].contains(address.input)
        case "27": address.input.hasPrefix("continuity.") || address.input == "frozen_steps"
        case "15": ["notes", "crf"].contains(address.input)
        case "49": address == refineDenoise ||
            (address != steps && address != sampler && !address.input.hasPrefix("preset.refine"))
        case "71": ["anchor_offset", "color_match", "color_match_strength"].contains(address.input)
        case "41", "50", "52", "102", "190", "206", "215:205", "300": true
        default: false
        }
    }

    func value(for field: H3CockpitField, graph: H3CockpitGraph) -> JSONValue? {
        if let address = field.address { return graph.value(at: address, overrides: overrides) }
        if field.kind == .branch { return .bool(renderBranches.contains { $0.rawValue == field.id }) }
        if field.kind == .stage { return .string(H3CockpitGraph.Stage.generateOnly.rawValue) }
        return nil
    }

    func isVisible(_ field: H3CockpitField, graph: H3CockpitGraph) -> Bool {
        (field.conditions ?? []).allSatisfy { condition in
            guard let source = Self.catalog?.fields.first(where: { $0.id == condition.field }) else { return false }
            return condition.matches(value(for: source, graph: graph))
        }
    }
}

extension Shot {
    func hasBlocking(in scene: PrevisScene?) -> Bool {
        if scene?.entities.isEmpty == false || plateID != nil || !guideFrames.isEmpty { return true }
        guard let mark = camera.marks.first else { return false }
        return camera != Shot.make(id: id, name: name, takeID: blockingTakeID, cameraMarkID: mark.id).camera
    }
}

extension H3CockpitFieldAddress {
    var fieldID: String {
        "\(node).\(input)"
    }
}

extension ProductionProject {
    func plan(sceneID: String, shot: Shot, scene currentScene: PrevisScene? = nil) throws -> ShotPlan {
        try resolved(storedPlan(.plan(sceneID, shot.id)), sceneID: sceneID, shot: shot, scene: currentScene)
    }

    /// The plan as a shot uses it: suggested when nothing is saved, and with a route for everything in the shot.
    private func resolved(
        _ stored: ShotPlan?, sceneID: SceneID, shot: Shot, scene currentScene: PrevisScene?
    ) -> ShotPlan {
        let scene = currentScene ?? scenes.first { $0.id == sceneID }
        var plan = stored ?? .suggested(for: shot, in: scene)
        let isNew = stored == nil
        plan.settleAssignment(for: shot)
        if let scene {
            let bound = Set(scene.entities.compactMap(\.referenceAssetSlug) + shot.referenceAssetSlugs)
            for slug in bound.sorted() where !plan.routes.contains(where: { $0.slug == slug }) {
                plan.routes.append(defaultRoute(for: slug, model: shot.model))
            }
        }
        if isNew {
            if plan.stylePreset != nil { plan.stylePreset = style(for: sceneID) }
            for member in sceneCast(sceneID) {
                if let person = member.wornBy { plan.assignOutfit(member.slug, to: person, assets: assets) }
            }
        }
        return plan
    }

    /// Nil when the shot has none yet.
    private func storedPlan(_ file: FilmFile) throws -> ShotPlan? {
        let plan: ShotPlan?
        do { plan = try history.read(ShotPlan.self, from: file) } catch let error where !(error is CocoaError) {
            throw try StudioError.message(Self.unreadablePlan(file.url(in: directory)))
        }
        // Only the current version opens. The file is left as it is and nothing is written.
        guard plan == nil || plan?.version == ShotPlan.currentVersion else {
            throw try StudioError.message(Self.unreadablePlan(file.url(in: directory)))
        }
        return plan
    }

    /// Finishes what 1.3 may have left open in a shot's plan when it stopped halfway through changing the shot's
    /// assets. Plans without that, and plans that cannot be read, are left untouched.
    func settlePlans(in document: ShotsDocument) throws {
        for scene in document.scenes {
            for shot in scene.shots {
                let file = FilmFile.plan(scene.id, shot.id)
                guard var plan = try? storedPlan(file), plan.routeIfAssigned != nil else { continue }
                plan.settleAssignment(for: shot)
                try history.save(nil) { film in try film.write(FilmFile.json(plan), to: file) }
            }
        }
    }

    private static func unreadablePlan(_ url: URL) -> String {
        "The shot plan \(url.lastPathComponent) in \(url.deletingLastPathComponent().path) is not in the current "
            + "format, so it was not opened or changed."
    }

    /// Saves the changes made to `base`, and nothing else. What someone else changed in the plan meanwhile stays, and
    /// a field changed on both sides is refused. Returns the plan as it is now.
    @discardableResult
    func savePlan(
        _ plan: ShotPlan, replacing base: ShotPlan, for shot: Shot, in scene: PrevisScene, as name: String? = nil,
        by author: FilmChange.Author = .person
    ) throws -> ShotPlan {
        let file = FilmFile.plan(scene.id, shot.id), place = place(scene.id, shot: shot.id)
        var change = try FilmChange(plan: base, to: plan, shot: shot.id, at: place)
        if let name { change.name = name }
        change.author = author
        return try history.save(change) { film in
            let current = try resolved(storedPlan(file), sceneID: scene.id, shot: shot, scene: scene)
            return try film.merge(plan, replacing: base, over: current, in: file, at: place)
        }
    }

    /// The first plan of a shot that is being made.
    func startPlan(_ plan: ShotPlan, sceneID: SceneID, shotID: ShotID) throws {
        let change = FilmChange(name: "Add shot", place: place(sceneID))
        try history.save(change) { film in try film.write(FilmFile.json(plan), to: .plan(sceneID, shotID)) }
    }
}
