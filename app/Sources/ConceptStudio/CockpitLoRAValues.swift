import ConceptCore
import Foundation

enum CockpitLoRAValues {
    static let text = H3CockpitFieldAddress(node: "155", input: "text")
    static let rows = H3CockpitFieldAddress(node: "155", input: "loras")

    static func couple(
        at address: H3CockpitFieldAddress, value: JSONValue, previous: JSONValue?
    ) throws -> H3CockpitGraph.Overrides {
        if address == rows {
            guard let rows = readLoRARows(value) else { throw StudioError.message("Check the LoRA adapter settings.") }
            let tokens = try rows.compactMap { try loraToken(for: $0) }
            var wrapper = value.objectValue ?? [:]
            wrapper["__value__"] = .array(rows)
            return [Self.rows: .object(wrapper), Self.text: .string(tokens.joined(separator: " "))]
        }
        guard address == text else { return [:] }
        guard let text = value.stringValue else { throw StudioError.message("Check the LoRA adapter text.") }
        let rows = try loraRows(from: text, preserving: previous)
        var wrapper = previous?.objectValue ?? [:]
        wrapper["__value__"] = .array(rows)
        return [Self.rows: .object(wrapper), Self.text: .string(text)]
    }

    private static func readLoRARows(_ value: JSONValue?) -> [JSONValue]? {
        value?.arrayValue ?? value?.objectValue?["__value__"]?.arrayValue
    }

    private static func loraStrength(_ value: JSONValue?) -> Double? {
        let text = value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let strength = value?.doubleValue ?? text.flatMap(Double.init), strength.isFinite else { return nil }
        return strength
    }

    private static func loraToken(for entry: JSONValue) throws -> String? {
        guard let row = entry.objectValue else { throw StudioError.message("Check the LoRA adapter settings.") }
        guard row["active"]?.boolValue == true else { return nil }
        guard let name = row["name"]?.stringValue, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.contains(where: { ":<>".contains($0) }), let strength = loraStrength(row["strength"]),
              let clipStrength = loraStrength(row["clipStrength"] ?? row["strength"]) else {
            throw StudioError.message("Each active LoRA needs a name and finite strength values.")
        }
        if clipStrength == strength { return "<lora:\(name):\(strength)>" }
        return "<lora:\(name):\(strength):\(clipStrength)>"
    }

    private static func loraRows(from text: String, preserving previous: JSONValue?) throws -> [JSONValue] {
        let pattern = /(?i)<lora:([^:<>]+):([^:<>]+)(?::([^:<>]+))?>/
        let tags = text.matches(of: pattern)
        let separators = text.replacing(pattern, with: "")
        guard separators.allSatisfy({ $0.isWhitespace || $0 == "," || $0 == ";" }) else {
            throw StudioError.message("Enter each LoRA as a complete <lora:name:strength> tag.")
        }
        var oldRows = readLoRARows(previous)?.compactMap(\.objectValue) ?? []
        let activeRows = try tags.map { match -> JSONValue in
            let name = String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
            let strength = JSONValue.string(String(match.output.2))
            let clip = match.output.3.map { JSONValue.string(String($0)) } ?? strength
            guard !name.isEmpty, let modelStrength = loraStrength(strength),
                  let clipStrength = loraStrength(clip) else {
                throw StudioError.message("Each LoRA tag needs a name and finite strength values.")
            }
            let prior = oldRows.firstIndex { $0["name"]?.stringValue == name }
            var row = prior.map { oldRows.remove(at: $0) } ?? [:]
            row["name"] = .string(name)
            row["active"] = .bool(true)
            row["strength"] = .double(modelStrength)
            row["clipStrength"] = .double(clipStrength)
            return .object(row)
        }
        return activeRows + oldRows.map { previous in
            var disabled = previous
            disabled["active"] = .bool(false)
            return .object(disabled)
        }
    }
}

extension H3CockpitGraph {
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
