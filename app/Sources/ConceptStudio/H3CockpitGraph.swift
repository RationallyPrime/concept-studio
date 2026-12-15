import ConceptCore
import Foundation

struct H3CockpitGraph: Sendable {
    struct Inputs: Equatable, Sendable {
        var scene: String
        var seconds: Double
        var shotCount: Int
        var seed: Int

        func validate(manual: Bool = false) throws {
            if !manual, scene.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw StudioError.message("Enter a scene description.")
            }
            let duration = manual ? H3CockpitGraph.manualSecondsRange : H3CockpitGraph.secondsRange
            guard duration.contains(seconds) else {
                let minimum = duration.lowerBound.formatted()
                let maximum = duration.upperBound.formatted()
                throw StudioError.message("Seconds per shot must be between \(minimum) and \(maximum).")
            }
            let count = manual ? H3CockpitGraph.manualShotCountRange : H3CockpitGraph.shotCountRange
            guard count.contains(shotCount) else {
                throw StudioError.message("Shot count must be between \(count.lowerBound) and \(count.upperBound).")
            }
            guard H3CockpitGraph.seedRange.contains(seed) else {
                throw StudioError.message("Seed must be a nonnegative integer.")
            }
        }
    }

    enum Stage: String, CaseIterable, Codable, Sendable {
        case generateOnly, enhanceOnly, assembleOnly, generateAndEnhance, generateAndAssemble
        case enhanceAndAssemble, all, gptImageOnly

        private var phases: (generate: Bool, enhance: Bool, assemble: Bool) {
            switch self {
            case .generateOnly: (true, false, false)
            case .enhanceOnly: (false, true, false)
            case .assembleOnly: (false, false, true)
            case .generateAndEnhance: (true, true, false)
            case .generateAndAssemble: (true, false, true)
            case .enhanceAndAssemble: (false, true, true)
            case .all: (true, true, true)
            case .gptImageOnly: (false, false, false)
            }
        }

        var generates: Bool {
            phases.generate
        }

        var enhances: Bool {
            phases.enhance
        }

        var assembles: Bool {
            phases.assemble
        }

        var outputNodeID: String {
            if self == .gptImageOnly { return "111" }
            if assembles { return H3CockpitGraph.assemblyNodeID }
            return enhances ? "81" : "71"
        }
    }

    enum Branch: String, CaseIterable, Codable, Sendable {
        case manualPrompts, flexAttention, sageAttention, sparseAttention, feta, nag, int8Backend
        case startFrame, endFrame, reference1, reference2, reference3, reference4, controlVideo, externalAudio
        case notifications, generationPreview, enhancementPreview, gptImage
    }

    static let defaultBranches: Set<Branch> = [
        .sparseAttention, .feta, .nag, .notifications, .generationPreview, .enhancementPreview,
    ]
    static let secondsRange = 2.0 ... 33.0
    static let shotCountRange = 1 ... 8 // MMH3ShotPromptWriter.MAX_SHOTS
    static let manualSecondsRange = 0.2 ... 150.0
    static let manualShotCountRange = 1 ... 999
    static let seedRange = 0 ... Int.max
    static let assemblyNodeID = "86"
    static let fileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "ConceptStudio/Cockpit/H3-Cockpit-organized-for-the-app.json")

    typealias Overrides = [H3CockpitFieldAddress: JSONValue]
    private static let sceneInput = H3CockpitFieldAddress(node: "127", input: "scene")
    private static let secondsInput = H3CockpitFieldAddress(node: "18", input: "seconds")
    private static let shotCountInput = H3CockpitFieldAddress(node: "27", input: "shot_count")
    private static let seedInput = H3CockpitFieldAddress(node: "15", input: "seed")

    private struct Template: Sendable {
        let base, optional, choices, repair: JSONObject
    }

    private static let resource = Result<Template, any Error> {
        guard let url = Bundle.module.url(forResource: "fixed-graph", withExtension: "json", subdirectory: "Cockpit"),
              let document = try JSONValue(parsing: Data(contentsOf: url)).objectValue,
              let base = document["base"]?.objectValue,
              let optional = document["optional"]?.objectValue,
              let choices = document["choices"]?.objectValue,
              let repair = document["repair"]?.objectValue else {
            throw StudioError.message("The fixed Cockpit workflow is missing from the app bundle.")
        }
        return Template(base: base, optional: optional, choices: choices, repair: repair)
    }

    static var stationNodeClasses: [String: String] {
        guard let template = try? resource.get() else { return [:] }
        return Dictionary(uniqueKeysWithValues: (template.base.pairs + template.optional.pairs).compactMap { id, node in
            node.objectValue?["class_type"]?.stringValue.map { (id, $0) }
        })
    }

    static func link(_ value: JSONValue) -> String? {
        guard let parts = value.arrayValue, parts.count == 2,
              let socket = parts[1].intValue, socket >= 0 else { return nil }
        return parts[0].stringValue
    }

    let defaults: Inputs
    /// The switches the graph was saved with: what its export ran. Project edits override them.
    let savedBranches: Set<Branch>
    private let graph: JSONObject
    private let optional: JSONObject
    private let template: Template

    var repairTemplate: JSONObject {
        template.repair
    }

    static func bundled() throws -> Self {
        let graph = try resource.get()
        return try Self(graph: graph.base, optional: graph.optional, branches: defaultBranches, template: graph)
    }

    static func load(from url: URL = fileURL) throws -> Self {
        try Self(data: Data(contentsOf: url))
    }

    /// Installs an API export, optionally with the workflow saved beside it for the settings of bypassed nodes.
    static func install(from sources: [URL], to destination: URL = fileURL) throws -> Self {
        var documents: [JSONObject] = []
        var raw = Data()
        for source in sources {
            let hasAccess = source.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { source.stopAccessingSecurityScopedResource() }
            }
            raw = try Data(contentsOf: source)
            guard let document = (try? JSONValue(parsing: raw))?.objectValue else {
                throw StudioError.message("\(source.lastPathComponent) is not a ComfyUI JSON file.")
            }
            documents.append(document)
        }
        let workflows = documents.filter { H3CockpitWorkflow($0) != nil }
        let exports = documents.filter { H3CockpitWorkflow($0) == nil }
        guard exports.count == 1, workflows.count <= 1 else {
            throw StudioError.message("Choose one H3 Cockpit API export, and optionally the workflow saved with it.")
        }
        let data = workflows.isEmpty ? raw : JSONValue.object([
            "prompt": .object(exports[0]), "workflow": .object(workflows[0]),
        ]).pythonDumpsData()
        let graph = try Self(data: data)
        try AtomicFile.write(data, to: destination)
        return graph
    }

    static func install(from source: URL, to destination: URL = fileURL) throws -> Self {
        try install(from: [source], to: destination)
    }

    /// Reads the settings of an H3 Cockpit API export. The app keeps its own wiring and stage switches, so nodes the
    /// export bypassed keep the built-in values and links in the export are ignored.
    init(data: Data) throws {
        let template = try Self.resource.get()
        let invalidGraph = StudioError.message("Choose the H3 Cockpit API JSON export (Export (API) in ComfyUI).")
        guard let document = (try? JSONValue(parsing: data))?.objectValue else { throw invalidGraph }
        let source = H3CockpitControlMigration.migrate(export: document["prompt"]?.objectValue ?? document)
            { template.base[$0] ?? template.optional[$0] }
        let workflow = document["workflow"]?.objectValue.flatMap(H3CockpitWorkflow.init)
        guard ["15", "71"].allSatisfy({ source[$0]?.objectValue?["class_type"] == template.base[$0]?
                .objectValue?["class_type"] }) else { throw invalidGraph }
        var base = template.base
        var optional = template.optional
        for (id, node) in source.pairs {
            guard let inputs = node.objectValue?["inputs"]?.objectValue else { throw invalidGraph }
            let className = node.objectValue?["class_type"]
            if let original = base[id]?.objectValue {
                guard original["class_type"] == className else { throw Self.mismatch(id, original) }
                base[id] = .object(Self.merge(inputs, into: original))
            } else if let original = optional[id]?.objectValue {
                guard original["class_type"] == className else { throw Self.mismatch(id, original) }
                optional[id] = .object(Self.merge(inputs, into: original))
            }
        }
        // The API export leaves out bypassed nodes; their settings come from the workflow saved with it.
        if let workflow {
            for (id, node) in template.base.pairs where source[id] == nil {
                if let original = node.objectValue, let inputs = workflow.inputs(for: id, matching: original) {
                    base[id] = .object(Self.merge(inputs, into: original))
                }
            }
            for (id, node) in template.optional.pairs where source[id] == nil {
                if let original = node.objectValue, let inputs = workflow.inputs(for: id, matching: original) {
                    optional[id] = .object(Self.merge(inputs, into: original))
                }
            }
        }
        try self.init(
            graph: base,
            optional: optional,
            branches: Self.branches(in: source, guidance: base["300"]),
            template: template
        )
    }

    /// What an API export ran: it holds only the nodes that were not bypassed.
    static func branches(in export: JSONObject, guidance: JSONValue?) -> Set<Branch> {
        let ran: [(Branch, String)] = [
            (.flexAttention, "52"), (.sageAttention, "215:205"), (.int8Backend, "206"), (.startFrame, "88"),
            (.endFrame, "90"), (.reference1, "92"), (.reference2, "94"), (.reference3, "96"), (.reference4, "98"),
            (.controlVideo, "102"), (.externalAudio, "106"), (.notifications, "87"), (.generationPreview, "190"),
            (.enhancementPreview, "191"), (.gptImage, "111"),
        ]
        var branches = Set(ran.filter { export[$0.1] != nil }.map(\.0))
        if export["127"] == nil { branches.insert(.manualPrompts) }
        // A bypassed Guidance node ran none of its passes, whatever its saved settings say.
        let settings = export["300"] == nil ? nil : guidance?.objectValue?["inputs"]?.objectValue
        if settings?["sparse_attention"]?.stringValue == "sol-attn" { branches.insert(.sparseAttention) }
        if settings?["feta"]?.boolValue == true { branches.insert(.feta) }
        if settings?["nag"]?.boolValue == true { branches.insert(.nag) }
        return branches
    }

    private init(graph: JSONObject, optional: JSONObject, branches: Set<Branch>, template: Template) throws {
        guard let defaults = Self.form(in: graph) else {
            throw StudioError.message("The Cockpit workflow needs usable scene, duration, shot count and seed values.")
        }
        self.defaults = defaults
        self.graph = graph
        self.optional = optional
        savedBranches = branches
        self.template = template
    }

    private static func mismatch(_ id: String, _ original: JSONObject) -> StudioError {
        let expected = original["class_type"]?.stringValue ?? "node"
        return StudioError.message("Node \(id) in this export is not the \(expected) the Cockpit expects.")
    }

    /// Widget values from the export replace the built-in ones; the built-in links stay. A dynamic choice from the
    /// export brings its own dependent values.
    private static func merge(_ inputs: JSONObject, into original: JSONObject) -> JSONObject {
        var merged = original["inputs"]?.objectValue ?? [:]
        let values = inputs.pairs.filter { link($0.value) == nil && merged[$0.key].flatMap(link) == nil }
        for (key, _) in values where !key.contains(".") {
            for existing in merged.keys where existing.hasPrefix(key + ".") {
                merged[existing] = nil
            }
        }
        for (key, value) in values {
            merged[key] = value
        }
        var node = original
        node["inputs"] = .object(merged)
        return node
    }

    private static func form(in graph: JSONObject) -> Inputs? {
        guard let scene = value(at: sceneInput, in: graph)?.stringValue,
              let seconds = value(at: secondsInput, in: graph)?.doubleValue,
              let shotCount = value(at: shotCountInput, in: graph)?.intValue,
              let seed = value(at: seedInput, in: graph)?.intValue else { return nil }
        return Inputs(scene: scene, seconds: seconds, shotCount: shotCount, seed: seed)
    }

    static func value(at address: H3CockpitFieldAddress, in graph: JSONObject) -> JSONValue? {
        graph[address.node]?.objectValue?["inputs"]?.objectValue?[address.input]
    }

    func value(at address: H3CockpitFieldAddress, overrides: Overrides = [:]) -> JSONValue? {
        let initial = initialValue(at: address)
        if let (selector, field) = dynamicField(at: address),
           let choice = (overrides[selector] ?? initialValue(at: selector))?.stringValue {
            let choiceDefaults = choiceDefaults(at: selector, choice: choice)
            guard let dynamicDefault = choiceDefaults?[field] else { return nil }
            let originalChoice = initialValue(at: selector)?.stringValue
            return overrides[address] ?? (choice == originalChoice ? initial : nil) ?? dynamicDefault
        }
        return overrides[address] ?? initial
    }

    func coupledLoRAValues(
        at address: H3CockpitFieldAddress,
        value: JSONValue,
        overrides: Overrides
    ) throws -> Overrides {
        try CockpitLoRAValues.couple(
            at: address,
            value: value,
            previous: overrides[CockpitLoRAValues.rows] ?? initialValue(at: CockpitLoRAValues.rows)
        )
    }

    private func initialValue(at address: H3CockpitFieldAddress) -> JSONValue? {
        Self.value(at: address, in: graph) ?? Self.value(at: address, in: optional)
    }

    private func dynamicField(at address: H3CockpitFieldAddress) -> (H3CockpitFieldAddress, String)? {
        let parts = address.input.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2, template.choices[address.node]?.objectValue?[parts[0]] != nil else { return nil }
        return (H3CockpitFieldAddress(node: address.node, input: parts[0]), parts[1])
    }

    private func choiceDefaults(at selector: H3CockpitFieldAddress, choice: String) -> JSONObject? {
        let selections = template.choices[selector.node]?.objectValue?[selector.input]?.objectValue
        return (selections?[choice] ?? selections?["*"])?.objectValue
    }

    func prompt(
        for inputs: Inputs,
        stage: Stage = .all,
        branches: Set<Branch> = defaultBranches,
        overrides: Overrides = [:]
    ) throws -> JSONObject {
        var prompt = patchForm(inputs)
        for (id, node) in optional.pairs {
            prompt.nodes[id] = node
        }
        let outputs = configureWiring(in: &prompt, stage: stage, branches: branches, overrides: overrides)
        let reachable = try prompt.reachable(from: outputs)
        let relevant = overrides.filter { reachable[$0.key.node] != nil }
        try apply(relevant, to: &prompt)
        try validateMedia(in: prompt, reachable: reachable)
        if stage.generates { try configurePrompts(in: &prompt, branches: branches, overrides: relevant) }
        return try Self.validatedRender(JSONObject(
            prompt.nodes.pairs.filter { reachable[$0.key] != nil }
                .map { ($0.key, $0.value) }
        ))
    }

    private func patchForm(_ inputs: Inputs) -> Draft {
        var prompt = Draft(graph)
        if inputs.scene != defaults.scene { prompt.set(Self.sceneInput, .string(inputs.scene)) }
        if inputs.seconds != defaults.seconds { prompt.set(Self.secondsInput, .double(inputs.seconds)) }
        if inputs.shotCount != defaults.shotCount { prompt.set(Self.shotCountInput, .int(inputs.shotCount)) }
        if inputs.seed != defaults.seed { prompt.set(Self.seedInput, .int(inputs.seed)) }
        return prompt
    }

    private func configureWiring(
        in prompt: inout Draft, stage: Stage, branches: Set<Branch>, overrides: Overrides
    ) -> [String] {
        if stage == .gptImageOnly { return [stage.outputNodeID, "112"] }
        configureMedia(in: &prompt, stage: stage, branches: branches)
        if stage.generates || stage.enhances { configureEngine(in: &prompt, stage: stage, branches: branches) }
        if stage.enhances { prompt.connect("81", "run", from: stage.generates ? "71" : "15") }
        if stage.assembles {
            prompt.connect(Self.assemblyNodeID, "run", from: stage.enhances ? "81" : (stage.generates ? "71" : "15"))
            // Assemble consults only validate_only. An assembly-only job does not need the diffusion model.
            if !stage.generates,
               !stage.enhances { prompt.connect(Self.assemblyNodeID, "options", from: "15", output: 1) }
        }
        var outputs = [stage.outputNodeID]
        if branches.contains(.gptImage) { outputs += ["111", "112"] }
        if stage.generates {
            outputs += ["202", "230", "237"]
            if branches.contains(.manualPrompts) {
                prompt.set("162", "any_01", nil)
                prompt.set("163", "any_01", nil)
            } else { outputs.append("171") }
        }
        if branches.contains(.notifications) {
            prompt.connect("87", "trigger", from: stage.outputNodeID)
            outputs.append("87")
        }
        return outputs
    }

    func apply(_ overrides: Overrides, to draft: inout Draft) throws {
        for (node, selectors) in template.choices.pairs {
            for (kind, _) in selectors.objectValue?.pairs ?? [] {
                let selector = H3CockpitFieldAddress(node: node, input: kind)
                guard let selection = overrides[selector]?.stringValue,
                      draft.value(selector)?.stringValue != selection else { continue }
                guard let selectedDefaults = choiceDefaults(at: selector, choice: selection) else {
                    throw StudioError.message("Choose a supported value for \(kind).")
                }
                try requireSavedPresetValues(
                    for: selector,
                    choice: selection,
                    schema: selectedDefaults,
                    overrides: overrides
                )
                draft.removeInputs(on: node, prefix: "\(kind).")
                for (field, value) in selectedDefaults.pairs {
                    draft.set(node, "\(kind).\(field)", value)
                }
            }
        }
        for (address, input) in overrides {
            if address == CockpitLoRAValues.rows || address == CockpitLoRAValues.text { continue }
            var declaredDefault: JSONValue?
            if let (selector, field) = dynamicField(at: address),
               let selected = (overrides[selector] ?? initialValue(at: selector))?.stringValue {
                guard let fieldDefault = choiceDefaults(at: selector, choice: selected)?[field] else { continue }
                declaredDefault = fieldDefault
            }
            guard let existing = draft.value(address) ?? declaredDefault,
                  Self.link(existing) == nil, Self.link(input) == nil else {
                throw StudioError.message("This workflow does not allow changing \(address.node).\(address.input).")
            }
            guard Self.matchesType(input, existing) else {
                throw StudioError.message("Invalid value for \(address.input).")
            }
            draft.set(address, input)
        }
        try Self.applyLoRAs(overrides, to: &draft)
    }

    private func requireSavedPresetValues(
        for selector: H3CockpitFieldAddress, choice: String, schema: JSONObject, overrides: Overrides
    ) throws {
        guard selector == .init(node: "49", input: "preset"), choice != "Custom",
              template.choices[selector.node]?.objectValue?[selector.input]?.objectValue?[choice] == nil else { return }
        guard schema.keys
            .allSatisfy({ overrides[.init(node: selector.node, input: "\(selector.input).\($0)")] != nil }) else {
            throw StudioError.message("Connect to ComfyUI and select the saved speed preset to read its settings.")
        }
    }

    private static func matchesType(_ value: JSONValue, _ existing: JSONValue) -> Bool {
        switch existing {
        case .string: value.stringValue != nil
        case .bool: value.boolValue != nil
        case .int, .double: value.doubleValue?.isFinite == true
        case .array: value.arrayValue != nil
        case .object: value.objectValue != nil
        case .null: value == .null
        }
    }
}

extension H3CockpitGraph {
    private func configureEngine(in prompt: inout Draft, stage: Stage, branches: Set<Branch>) {
        if branches.contains(.int8Backend) {
            prompt.connect("206", "model", from: "155")
            prompt.connect("192", "model", from: "206")
        } else {
            prompt.connect("192", "model", from: "155")
        }
        prompt.connect("49", "model", from: "192")
        var engine = "50"
        if branches.contains(.sageAttention) {
            prompt.connect("215:205", "model", from: engine)
            engine = "215:205"
        }
        prompt.connect("300", "model", from: engine)
        prompt.set("300", "sparse_attention", .string(branches.contains(.sparseAttention) ? "sol-attn" : "off"))
        prompt.set("300", "feta", .bool(branches.contains(.feta)))
        prompt.set("300", "nag", .bool(branches.contains(.nag)))
        engine = "300"
        if branches.contains(.flexAttention) {
            prompt.connect("52", "model", from: engine)
            engine = "52"
        }
        if stage.enhances {
            prompt.connect("191", "model", from: engine)
            prompt.connect("81", "model", from: branches.contains(.enhancementPreview) ? "191" : engine)
        }
        if stage.generates {
            if branches.contains(.controlVideo) {
                prompt.connect("102", "model", from: engine)
                engine = "102"
            }
            prompt.connect("190", "model", from: engine)
            prompt.connect("71", "model", from: branches.contains(.generationPreview) ? "190" : engine)
        }
    }

    static let references: [(Branch, String)] = [
        (.reference1, "92"), (.reference2, "94"), (.reference3, "96"), (.reference4, "98"),
    ]

    private func configureMedia(in prompt: inout Draft, stage: Stage, branches: Set<Branch>) {
        if stage.generates {
            // MMH3 • References carries the scene's frames and pictures to Generate and the prompt writer.
            // As in the v4 workflow, the writer and Generate also take them on their own sockets.
            if branches.contains(.startFrame) {
                for (node, socket) in [("192", "start_frame"), ("127", "start_frame"), ("71", "first_frame")] {
                    prompt.connect(node, socket, from: "88")
                }
            }
            if branches.contains(.endFrame) {
                prompt.connect("192", "end_frame", from: "90")
                prompt.connect("127", "end_frame", from: "90")
            }
            for (index, reference) in Self.references.enumerated() where branches.contains(reference.0) {
                prompt.connect("192", "picture_\(index + 1)", from: reference.1)
                prompt.connect("127", "reference_\(index + 1)", from: reference.1)
            }
        }
        if branches.contains(.externalAudio) { prompt.connect(Self.assemblyNodeID, "external_audio", from: "106") }
    }

    private func validateMedia(in prompt: Draft, reachable: JSONObject) throws {
        let media = [
            ("88", "image", "Choose a Start frame on the ComfyUI server."),
            ("90", "image", "Choose an End frame on the ComfyUI server."),
            ("100", "video", "Choose a control video on the ComfyUI server."),
            ("106", "audio", "Choose replacement audio on the ComfyUI server."),
            ("111", "prompt", "Enter a prompt for GPT Image."),
        ]
        for (id, field, message) in media where reachable[id] != nil {
            try prompt.requireText(id, field, message: message)
        }
        var seenGap = false
        for (index, reference) in Self.references.enumerated() {
            let id = reference.1
            guard reachable[id] != nil else { seenGap = true; continue }
            if seenGap {
                throw StudioError.message("Enable reference images in order, starting with Reference 1.")
            }
            try prompt.requireText(id, "image", message: "Choose Reference \(index + 1) on the ComfyUI server.")
        }
    }

    private func configurePrompts(in prompt: inout Draft, branches: Set<Branch>, overrides: Overrides) throws {
        let manual = branches.contains(.manualPrompts)
        guard let form = Self.form(in: prompt.nodes)
        else { throw StudioError.message("Check the Cockpit run settings.") }
        try form.validate(manual: manual)
        if manual {
            let boxes = prompt.input("35", "shots_json")?.stringValue ?? ""
            let first = prompt.input("35", "first_shot")?.intValue ?? 1
            try Self.validateManual(boxes, startingAt: first, count: form.shotCount)
            return
        }
        let continuity = H3CockpitFieldAddress(node: "27", input: "continuity")
        let refMods = Self.activeRefModNames(in: prompt)
        if branches.contains(.reference1) || !refMods.isEmpty || overrides[continuity] != nil {
            let mode = prompt.value(continuity)?.stringValue ?? "relay"
            // Pictures now reach the writer through MMH3 • References, not the Long take.
            let context: JSONObject = [
                "continuity": .string(mode),
                "take_references": .bool(false),
                "refmods": .array(refMods),
            ]
            prompt.set("127", "graph_context", .string(JSONValue.object(context).pythonDumps()))
        }
    }

    static func activeRefModNames(in prompt: Draft) -> [JSONValue] {
        let prefix = "refmod: "
        guard prompt.input("192", "refmod_strength")?.doubleValue != 0 else { return [] }
        var names = Set<String>()
        return (1 ... 6).compactMap { slot in
            guard let choice = prompt.input("192", "item_\(slot)")?.stringValue, choice.hasPrefix(prefix) else {
                return nil
            }
            let name = String(choice.dropFirst(prefix.count))
            return names.insert(name).inserted ? .string(name) : nil
        }
    }

    private static func validateManual(_ boxes: String, startingAt first: Int, count: Int) throws {
        guard let shots = (try? JSONValue(parsing: boxes))?.arrayValue,
              shots.allSatisfy({ $0.objectValue != nil }) else {
            throw StudioError.message("Check the manual shot prompts.")
        }
        // First shot 0 continues after the latest shot on the server.
        guard first != 0 else { return }
        guard first > 0, first <= shots.count,
              count <= shots.count - first + 1,
              shots.dropFirst(first - 1).prefix(count).allSatisfy({ shot in
                  let text = shot.objectValue?["text"]?.stringValue ?? ""
                  return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { throw StudioError.message("Enter a manual prompt for each selected shot.") }
    }
}

private extension H3CockpitGraph {
    static func applyLoRAs(_ overrides: Overrides, to draft: inout Draft) throws {
        if let rows = overrides[CockpitLoRAValues.rows], let text = overrides[CockpitLoRAValues.text] {
            // Preserve inactive rows while the person is halfway through typing a tag; reject that draft on render.
            _ = try CockpitLoRAValues.couple(at: CockpitLoRAValues.text, value: text, previous: rows)
        }
        let address = overrides[CockpitLoRAValues.rows] == nil ? CockpitLoRAValues.text : CockpitLoRAValues.rows
        if let value = overrides[address] {
            let coupled = try CockpitLoRAValues.couple(
                at: address,
                value: value,
                previous: draft.value(CockpitLoRAValues.rows)
            )
            for (key, input) in coupled {
                draft.set(key, input)
            }
        }
    }
}
