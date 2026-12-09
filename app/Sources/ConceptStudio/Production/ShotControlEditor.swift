import ConceptCore
import SwiftUI

struct ShotControlEditor: View {
    @Binding var plan: ShotPlan
    let graph: H3CockpitGraph
    let field: H3CockpitField
    var title: String?
    private var label: String {
        title ?? field.label
    }

    private var value: JSONValue? {
        plan.value(for: field, graph: graph)
    }

    var body: some View {
        Group {
            switch field.kind {
            case .branch, .toggle:
                Toggle(label, isOn: Binding(get: { value?.boolValue ?? false }, set: { save(.bool($0)) }))
            case .integer:
                LabeledContent(label) {
                    TextField(
                        label,
                        value: Binding(get: { value?.intValue ?? 0 }, set: { save(.int($0)) }),
                        format: .number.grouping(.never)
                    ).frame(maxWidth: 88)
                }
            case .decimal:
                LabeledContent(label) {
                    TextField(
                        label,
                        value: Binding(get: { value?.doubleValue ?? 0 }, set: { save(.double($0)) }),
                        format: .number.precision(.fractionLength(0 ... 5))
                    ).frame(maxWidth: 88)
                }
            case .choice:
                Text(label).font(.callout.weight(.semibold))
                Picker(label, selection: string) {
                    let current = string.wrappedValue
                    let options = field.options ?? []
                    if !options.contains(current) { Text(current).tag(current) }
                    ForEach(options, id: \.self) { Text(field.optionTitle($0)).tag($0) }
                }.labelsHidden()
            default:
                VStack(alignment: .leading) {
                    Text(label).font(.callout)
                    TextField(label, text: string, axis: .vertical)
                }
            }
        }.help(field.help)
    }

    private var string: Binding<String> {
        Binding(get: { value?.stringValue ?? "" }, set: { save(.string($0)) })
    }

    private func save(_ value: JSONValue) {
        if let branch = H3CockpitGraph.Branch(rawValue: field.id) {
            if value.boolValue == true { plan.branches.insert(branch) } else { plan.branches.remove(branch) }
        } else if let address = field.address {
            if let number = value.doubleValue,
               !number.isFinite || field.minimum.map({ number < $0 }) == true || field.maximum
                   .map({ number > $0 }) == true {
                return
            }
            plan.controls[address.fieldID] = value
        }
    }
}

/// The inspector's additional graph fields belong beside the setting they affect.
enum ShotAdvancedSection {
    case production, creative, generation, references, blocking

    init?(field: H3CockpitField) {
        if let branch = H3CockpitGraph.Branch(rawValue: field.id) {
            switch branch {
            case .startFrame, .endFrame, .controlVideo: return nil
            default: self = .generation
            }
            return
        }
        guard let address = field.address else { return nil }
        switch (address.node, address.input) {
        case ("49", "preset"), ("35", "style"), ("35", "soundscape"), ("35", "music"): return nil
        case ("15", "notes"): self = .production
        case ("35", _): self = .creative
        case ("192", _): self = .references
        case ("102", _), ("71", _): self = .blocking
        default: self = .generation
        }
    }
}

struct ShotAdvancedControls: View {
    let section: ShotAdvancedSection
    @Binding var plan: ShotPlan

    static let graph = try? ShotPlan.graph()

    var body: some View {
        if let graph = Self.graph {
            let fields = (ShotPlan.catalog?.fields.filter { $0.address == ShotPlan.sampler } ?? [])
                + ShotPlan.advancedFields
            ForEach(fields.filter { ShotAdvancedSection(field: $0) == section && plan.isVisible($0, graph: graph) }) {
                ShotControlEditor(plan: $plan, graph: graph, field: $0)
            }
        }
    }
}
