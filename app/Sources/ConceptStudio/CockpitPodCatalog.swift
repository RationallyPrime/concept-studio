import ConceptCore
import Foundation

/// Menus are supplied by the connected pod. A saved speed preset carries its own sampler values.
struct CockpitPodCatalog {
    var options: [String: [String: [String]]] = [:]
    var variants: [String: [String: [String: JSONObject]]] = [:]
    var variantOptions: [String: [String: [String: [String: [String]]]]] = [:]
    var loras: [String] = []

    init(_ info: JSONObject = [:], classes: Set<String> = []) {
        for name in classes {
            guard let inputs = info[name]?.objectValue?["input"]?.objectValue else { continue }
            options[name] = [:]
            for group in ["required", "optional"] {
                for (key, field) in inputs[group]?.objectValue?.pairs ?? [] {
                    let menu = Self.menu(field)
                    if !menu.isEmpty { options[name, default: [:]][key] = menu }
                    let tuple = field.arrayValue ?? []
                    guard tuple.first?.stringValue == "COMFY_DYNAMICCOMBO_V3",
                          let choices = tuple.dropFirst().first?.objectValue?["options"]?.arrayValue else { continue }
                    for option in choices {
                        guard let title = option.objectValue?["key"]?.stringValue else { continue }
                        var defaults: JSONObject = [:]
                        var childMenus: [String: [String]] = [:]
                        for socketGroup in ["required", "optional"] {
                            let children = option.objectValue?["inputs"]?.objectValue?[socketGroup]?.objectValue
                            for (childKey, child) in children?.pairs ?? [] {
                                let choices = Self.menu(child)
                                if !choices.isEmpty { childMenus[childKey] = choices }
                                defaults[childKey] = child.arrayValue?.dropFirst().first?.objectValue?["default"]
                                    ?? choices.first.map(JSONValue.string)
                            }
                        }
                        variants[name, default: [:]][key, default: [:]][title] = defaults
                        variantOptions[name, default: [:]][key, default: [:]][title] = childMenus
                    }
                    options[name, default: [:]][key] = choices.compactMap { $0.objectValue?["key"]?.stringValue }
                }
            }
        }
    }

    private static func menu(_ field: JSONValue) -> [String] {
        let tuple = field.arrayValue ?? []
        let menu = tuple.first?.arrayValue ?? tuple.dropFirst().first?.objectValue?["options"]?.arrayValue
        return menu?.compactMap(\.stringValue) ?? []
    }
}
