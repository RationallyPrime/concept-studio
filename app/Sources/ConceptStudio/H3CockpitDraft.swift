import ConceptCore
import Foundation

extension H3CockpitGraph {
    /// The API prompt being assembled for one queue request.
    struct Draft {
        var nodes: JSONObject

        init(_ nodes: JSONObject) {
            self.nodes = nodes
        }

        func value(_ address: H3CockpitFieldAddress) -> JSONValue? {
            H3CockpitGraph.value(at: address, in: nodes)
        }

        func input(_ id: String, _ input: String) -> JSONValue? {
            value(.init(node: id, input: input))
        }

        mutating func set(_ address: H3CockpitFieldAddress, _ value: JSONValue?) {
            set(address.node, address.input, value)
        }

        mutating func set(_ id: String, _ input: String, _ value: JSONValue?) {
            guard var node = nodes[id]?.objectValue, var inputs = node["inputs"]?.objectValue else { return }
            inputs[input] = value
            node["inputs"] = .object(inputs)
            nodes[id] = .object(node)
        }

        mutating func connect(_ id: String, _ input: String, from source: String, output: Int = 0) {
            set(id, input, .array([.string(source), .int(output)]))
        }

        mutating func removeInputs(on id: String, prefix: String) {
            for key in nodes[id]?.objectValue?["inputs"]?.objectValue?.keys ?? [] where key.hasPrefix(prefix) {
                set(id, key, nil)
            }
        }

        func requireText(_ id: String, _ key: String, message: String) throws {
            guard let value = input(id, key)?.stringValue,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw StudioError.message(message) }
        }

        func reachable(from outputs: [String]) throws -> JSONObject {
            var checked = Set<String>()
            var pending = outputs
            while let id = pending.popLast() {
                guard checked.insert(id).inserted else { continue }
                guard let inputs = nodes[id]?.objectValue?["inputs"]?.objectValue else {
                    throw StudioError.message("The fixed Cockpit workflow has a missing node.")
                }
                pending += inputs.pairs.compactMap { H3CockpitGraph.link($0.value) }
            }
            return JSONObject(nodes.pairs.filter { checked.contains($0.key) }.map { ($0.key, $0.value) })
        }
    }
}
