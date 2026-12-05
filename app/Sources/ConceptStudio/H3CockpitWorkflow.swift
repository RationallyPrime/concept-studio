import ConceptCore
import Foundation

/// A ComfyUI workflow save (the file Save writes, not Export (API)). The API export leaves out every bypassed node, so
/// the Cockpit reads their settings from here, named by the built-in node's widget inputs in order.
struct H3CockpitWorkflow {
    private struct Node {
        let values: JSONValue?
        let linkedWidgets: Set<String>
    }

    private static let seedControls: Set = ["fixed", "increment", "decrement", "randomize"]
    private let nodes: [String: Node]

    init?(_ document: JSONObject) {
        guard let list = document["nodes"]?.arrayValue else { return nil }
        var children: [String: [JSONObject]] = [:]
        for subgraph in document["definitions"]?.objectValue?["subgraphs"]?.arrayValue ?? [] {
            guard let graph = subgraph.objectValue, let id = graph["id"]?.stringValue else { continue }
            children[id] = (graph["nodes"]?.arrayValue ?? []).compactMap(\.objectValue)
        }
        var nodes: [String: Node] = [:]
        for case let .object(item) in list {
            guard let id = Self.id(item) else { continue }
            nodes[id] = Self.node(item)
            // A subgraph instance's own nodes are addressed as instance:inner, as in the API export.
            for child in children[item["type"]?.stringValue ?? ""] ?? [] {
                if let inner = Self.id(child) { nodes["\(id):\(inner)"] = Self.node(child) }
            }
        }
        self.nodes = nodes
    }

    /// The settings of node `id`, or nil when the workflow lacks it or its values do not line up with `original`.
    func inputs(for id: String, matching original: JSONObject) -> JSONObject? {
        guard let node = nodes[id], let inputs = original["inputs"]?.objectValue else { return nil }
        if let named = node.values?.objectValue {
            // Some nodes (Video Helper Suite) save their widgets by name.
            return JSONObject(named.pairs.filter { key, value in
                inputs[key].map { H3CockpitGraph.link($0) == nil && Self.sameType(value, $0) } ?? false
            }.map { ($0.key, $0.value) })
        }
        guard let values = node.values?.arrayValue else { return [:] }
        var result = JSONObject()
        var position = 0
        for (key, built) in inputs.pairs {
            let linked = H3CockpitGraph.link(built) != nil
            // Sockets have no widget slot; a widget converted to a socket keeps its slot.
            guard !linked || node.linkedWidgets.contains(key) else { continue }
            guard position < values.count else { return nil }
            let value = values[position]
            position += 1
            if !linked {
                guard Self.sameType(value, built) else { return nil }
                result[key] = value
            }
            // ComfyUI saves a seed's "control after generate" right after it.
            if case .int = built, position < values.count, let control = values[position].stringValue,
               Self.seedControls.contains(control) { position += 1 }
        }
        return result
    }

    private static func id(_ item: JSONObject) -> String? {
        switch item["id"] {
        case let .int(number): String(number)
        case let .string(text): text
        default: nil
        }
    }

    private static func node(_ item: JSONObject) -> Node {
        let linked = (item["inputs"]?.arrayValue ?? []).compactMap { input -> String? in
            guard let socket = input.objectValue, socket["widget"] != nil, socket["link"].map({ $0 != .null }) == true
            else { return nil }
            return socket["name"]?.stringValue
        }
        return Node(values: item["widgets_values"], linkedWidgets: Set(linked))
    }

    private static func sameType(_ value: JSONValue, _ built: JSONValue) -> Bool {
        switch built {
        case .string: value.stringValue != nil
        case .bool: value.boolValue != nil
        case .int, .double: value.doubleValue?.isFinite == true
        case .array: value.arrayValue != nil
        case .object: value.objectValue != nil
        case .null: true
        }
    }
}
