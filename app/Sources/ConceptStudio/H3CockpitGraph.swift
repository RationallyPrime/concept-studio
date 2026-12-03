import ConceptCore
import Foundation

struct H3CockpitGraph: Sendable {
    struct Inputs: Equatable, Sendable {
        var scene: String
        var seconds: Double
        var shotCount: Int
        var seed: Int

        func validate() throws {
            guard !scene.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw StudioError.message("Enter a scene description.")
            }
            guard H3CockpitGraph.secondsRange.contains(seconds) else {
                let range = H3CockpitGraph.secondsRange
                let minimum = range.lowerBound.formatted()
                let maximum = range.upperBound.formatted()
                throw StudioError.message("Seconds per shot must be between \(minimum) and \(maximum).")
            }
            guard H3CockpitGraph.shotCountRange.contains(shotCount) else {
                let range = H3CockpitGraph.shotCountRange
                throw StudioError.message("Shot count must be between \(range.lowerBound) and \(range.upperBound).")
            }
            guard H3CockpitGraph.seedRange.contains(seed) else {
                throw StudioError.message("Seed must be a nonnegative integer.")
            }
        }
    }

    static let secondsRange = 2.0 ... 33.0
    static let shotCountRange = 1 ... 3
    static let seedRange = 0 ... Int.max
    static let assemblyNodeID = "86"

    static let fileURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "ConceptStudio/Cockpit/H3-Cockpit-organized-for-the-app.json")

    typealias InputAddress = (nodeID: String, key: String)
    private static let sceneInput: InputAddress = ("127", "scene")
    private static let secondsInput: InputAddress = ("18", "seconds")
    private static let shotCountInput: InputAddress = ("27", "shot_count")
    private static let seedInput: InputAddress = ("29", "value")

    let defaults: Inputs
    private let graph: JSONObject

    static func load(from url: URL = fileURL) throws -> Self {
        try Self(data: Data(contentsOf: url))
    }

    static func install(from source: URL, to destination: URL = fileURL) throws -> Self {
        let hasAccess = source.startAccessingSecurityScopedResource()
        defer {
            if hasAccess { source.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: source)
        let graph = try Self(data: data)
        try AtomicFile.write(data, to: destination)
        return graph
    }

    init(data: Data) throws {
        let invalidGraph = StudioError.message("Choose the 31-node H3 Cockpit API JSON export.")
        guard let graph = (try? JSONValue(parsing: data))?.objectValue,
              graph.count == Self.nodeClasses.count else { throw invalidGraph }
        for (nodeID, className) in Self.nodeClasses {
            guard let node = graph[nodeID]?.objectValue,
                  node["class_type"]?.stringValue == className,
                  node["inputs"]?.objectValue != nil else { throw invalidGraph }
        }

        func value(at address: InputAddress) -> JSONValue? {
            graph[address.nodeID]?.objectValue?["inputs"]?.objectValue?[address.key]
        }

        for (input, source, socket) in Self.formLinks {
            guard value(at: input) == .array([.string(source), .int(socket)]) else { throw invalidGraph }
        }
        guard let scene = value(at: Self.sceneInput)?.stringValue,
              let seconds = value(at: Self.secondsInput)?.doubleValue,
              let shotCount = value(at: Self.shotCountInput)?.intValue,
              let seed = value(at: Self.seedInput)?.intValue else {
            throw invalidGraph
        }
        let defaults = Inputs(scene: scene, seconds: seconds, shotCount: shotCount, seed: seed)
        try defaults.validate()
        self.defaults = defaults
        self.graph = graph
    }

    func prompt(for inputs: Inputs) throws -> JSONObject {
        try inputs.validate()
        var prompt = graph

        func setInput(_ address: InputAddress, to value: JSONValue) {
            guard var node = prompt[address.nodeID]?.objectValue,
                  var nodeInputs = node["inputs"]?.objectValue else { return }
            nodeInputs[address.key] = value
            node["inputs"] = .object(nodeInputs)
            prompt[address.nodeID] = .object(node)
        }

        if inputs.scene != defaults.scene { setInput(Self.sceneInput, to: .string(inputs.scene)) }
        if inputs.seconds != defaults.seconds { setInput(Self.secondsInput, to: .double(inputs.seconds)) }
        if inputs.shotCount != defaults.shotCount { setInput(Self.shotCountInput, to: .int(inputs.shotCount)) }
        if inputs.seed != defaults.seed { setInput(Self.seedInput, to: .int(inputs.seed)) }
        return prompt
    }

    static let nodeClasses = [
        "15": "MMH3Run",
        "18": "MMH3ShotSettings",
        "27": "MMH3LongTake",
        "29": "PrimitiveInt",
        "31": "PrimitiveInt",
        "35": "MMH3ShotPrompts",
        "37": "MMH3EnhancementSuffix",
        "49": "MMH3SpeedPreset",
        "50": "MMH3VRAMProfile",
        "71": "MMH3GenerateTakes",
        "81": "MMH3EnhanceTakes",
        assemblyNodeID: "MMH3AssembleScene",
        "87": "MMH3Notify",
        "127": "MMH3ShotPromptWriter",
        "140": "MMH3EnhanceSettings",
        "155": "Lora Loader (LoraManager)",
        "162": "Any Switch (rgthree)",
        "163": "Any Switch (rgthree)",
        "171": "StringConcatenate",
        "190": "ModelPreviewOverrideKJ",
        "191": "ModelPreviewOverrideKJ",
        "202": "PreviewAny",
        "217": "H3ForgeFETA",
        "230": "PreviewAny",
        "236": "MMH3ShotPrompts",
        "237": "PreviewAny",
        "41:114": "CLIPLoader",
        "41:115": "VAELoader",
        "41:116": "VAELoader",
        "41:117": "UNETLoader",
        "216:51": "BlockSparseAttention",
    ]

    static let formLinks: [(input: InputAddress, source: String, socket: Int)] = [
        (("71", "frames_per_shot"), "18", 2),
        (("71", "base_seed"), "29", 0),
        (("71", "options"), "27", 0),
        (("71", "shots"), "162", 0),
        (("127", "shots"), "27", 1),
        (("127", "seconds"), "18", 3),
        (("127", "continuity"), "27", 2),
        (("162", "any_01"), "236", 0),
        (("236", "text_1"), "127", 0),
        (("236", "text_2"), "127", 1),
        (("236", "text_3"), "127", 2),
    ]
}
