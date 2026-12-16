import ConceptCore
import Foundation

enum ProductionGraphCapabilities {
    /// Check the frozen workflow against the selected server. Uploaded inputs acquire their
    /// content-addressed names during staging and cannot already be required in its file menus.
    static func validate(_ take: TakeRecord, info: JSONObject) throws {
        let staged = Set(take.inputs.compactMap(\.socket))
        for kind in take.finish?.requiredNodes ?? [] where info[kind]?.objectValue == nil {
            throw missing(kind)
        }
        try validateIngredients(take, info: info)
        try validatePixel(take, info: info)
        for (id, node) in take.request.graph.pairs where !take.hasTimedGuide || id == "71" || id.hasPrefix("anchor-") {
            // Managed H3 already checks its engine separately. Check the extension and its actual loaders here.
            guard let kind = node.objectValue?["class_type"]?.stringValue,
                  let inputs = node.objectValue?["inputs"]?.objectValue else {
                throw StudioError.message("Restore the frozen production workflow.")
            }
            guard let schema = info[kind]?.objectValue?["input"]?.objectValue else { throw missing(kind) }
            var required = schema["required"]?.objectValue ?? [:]
            var optional = schema["optional"]?.objectValue ?? [:]
            // Comfy v3 exposes the selected SaveVideo codec and resize controls as dotted child inputs.
            if take.request.renderModel == .ltx25 {
                for (name, value) in inputs.pairs {
                    guard let tuple = (required[name] ?? optional[name])?.arrayValue,
                          tuple.first?.stringValue == "COMFY_DYNAMICCOMBO_V3",
                          let options = tuple.dropFirst().first?.objectValue?["options"]?.arrayValue,
                          let children = options.first(where: { $0.objectValue?["key"] == value })?
                              .objectValue?["inputs"]?.objectValue else { continue }
                    for (child, field) in children["required"]?.objectValue?
                        .pairs ?? [] {
                        required[name + "." + child] = field
                    }
                    for (child, field) in children["optional"]?.objectValue?
                        .pairs ?? [] {
                        optional[name + "." + child] = field
                    }
                }
            }
            if let absent = required.keys.first(where: { inputs[$0] == nil }) {
                throw StudioError.message("The installed \(kind) requires an additional input, \(absent).")
            }
            for (key, value) in inputs.pairs {
                guard let field = (required[key] ?? optional[key])?.arrayValue, let type = field.first else {
                    throw StudioError.message("The installed \(kind) does not support input \(key).")
                }
                if staged.contains(.init(node: id, input: key)) || H3CockpitGraph.link(value) != nil { continue }
                let choices = type.arrayValue ?? field.dropFirst().first?.objectValue?["options"]?.arrayValue
                if let choices, !choices.contains(where: { $0 == value || $0.objectValue?["key"] == value }) {
                    if take.request.renderModel == .ltx25, value.stringValue?.hasSuffix(".safetensors") == true {
                        throw StudioError
                            .message(
                                "LTX weights missing. Check your Hugging Face token and Lightricks access."
                            )
                    }
                    throw StudioError.message("The selected pod does not offer the requested \(kind) \(key).")
                }
            }
        }
    }

    /// A model file and the menu that has to offer it.
    struct File {
        let kind: String
        let input: String
        let name: String
    }

    /// The nodes and files this server does not list. Empty means ready.
    static func missing(nodes: [String], files: [File], in info: JSONObject) -> [String] {
        nodes.filter { info[$0]?.objectValue == nil } + files.filter { file in
            let input = info[file.kind]?.objectValue?["input"]?.objectValue
            let field = (input?["required"]?.objectValue?[file.input] ?? input?["optional"]?.objectValue?[file.input])?
                .arrayValue
            let choices = field?.first?.arrayValue ?? field?.dropFirst().first?.objectValue?["options"]?.arrayValue
            return choices?.contains(.string(file.name)) != true
        }.map(\.name)
    }

    private static func validatePixel(_ take: TakeRecord, info: JSONObject) throws {
        guard take.pixelPromotion != nil else { return }
        let absent = LTXPixelUpscale.missing(in: info)
        guard absent.isEmpty else {
            throw StudioError.message("This pod cannot run Pixel 2×. Missing: " + absent.joined(separator: ", "))
        }
    }

    private static func validateIngredients(_ take: TakeRecord, info: JSONObject) throws {
        guard let recipe = take.ingredients else { return }
        try LTXIngredients.validateReachableGraph(take.request.graph, backbone: recipe.backbone)
        let missing = LTXIngredients.missing(in: info, for: recipe.backbone)
        guard missing.isEmpty else {
            throw StudioError
                .message("This pod cannot render Ingredients with the \(recipe.backbone.title) files. Missing: " +
                    missing.joined(separator: ", "))
        }
    }

    private static func missing(_ kind: String) -> StudioError {
        .message("The selected pod does not have the required node \(kind).")
    }
}
