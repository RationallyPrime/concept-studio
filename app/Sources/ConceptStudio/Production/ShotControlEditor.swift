import ConceptCore
import PrevisCore
import SwiftUI

struct ShotControlEditor: View {
    @Binding var plan: ShotPlan
    let graph: H3CockpitGraph
    let field: H3CockpitField
    var title: String?
    var inline = false
    var info: String?
    private var label: String {
        title ?? field.label
    }

    private var value: JSONValue? {
        plan.value(for: field, graph: graph)
    }

    var body: some View {
        control.help(info ?? field.help)
    }

    @ViewBuilder private var control: some View {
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
            let number = TextField(
                label,
                value: Binding(get: { value?.doubleValue ?? 0 }, set: { save(.double($0)) }),
                format: .number.precision(.fractionLength(0 ... 5))
            ).accessibilityLabel(label)
            if inline {
                number.controlSize(.small)
            } else {
                LabeledContent(label) { number.frame(maxWidth: 88) }
            }
        case .choice:
            Text(label).font(.callout.weight(.semibold))
            Picker(label, selection: string) {
                let current = string.wrappedValue
                let sage = field.address == H3CockpitGraph.sageMode
                let options = sage ? H3CockpitGraph.stockSageModes : field.options ?? []
                if !options.contains(current) { Text(current).tag(current).disabled(sage) }
                ForEach(options, id: \.self) { Text(field.optionTitle($0)).tag($0) }
            }.labelsHidden()
        default:
            VStack(alignment: .leading) {
                HStack(spacing: 3) {
                    Text(label).font(.callout)
                    if let info { ShotInfo(info) }
                }
                TextField(label, text: string, axis: .vertical)
            }
        }
    }

    private var string: Binding<String> {
        Binding(get: { value?.stringValue ?? "" }, set: { save(.string($0)) })
    }

    private func save(_ value: JSONValue) {
        if let branch = H3CockpitGraph.Branch(rawValue: field.id) {
            if value.boolValue == true {
                if branch == .sparseAttention { plan.branches.remove(.flexAttention) }
                if branch == .flexAttention { plan.branches.remove(.sparseAttention) }
                plan.branches.insert(branch)
            } else {
                plan.branches.remove(branch)
            }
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

/// Shot-facing fields for the editor and the frozen take. Rendering keeps the complete graph.
enum ShotFieldSection {
    case basic, production, direction, guidance, attention, speed, speedModifiers, references, blocking, receipt, hidden

    static let fetaWeight = "300.feta_weight_per_frame"
    static let nagStrength = "300.nag_scale"

    init(id: String) {
        switch id {
        case "35.style", "35.music", "35.soundscape", "18.aspect_ratio", "18.aspect_ratio.megapixels",
             "18.aspect_ratio.width", "18.aspect_ratio.height", "49.preset": self = .basic
        case "15.notes": self = .production
        case "35.reference_sections", "35.negative": self = .direction
        case Self.fetaWeight, Self.nagStrength, "300.nag", "300.feta": self = .guidance
        case ShotPlan.steps.fieldID, ShotPlan.sampler.fieldID, "49.preset.scheduler",
             ShotPlan.refineDenoise.fieldID: self = .speed
        case "49.preset.strength", "49.preset.shift_video", "49.preset.shift_audio",
             "49.preset.sigmas": self = .speedModifiers
        case "102.strength", "102.start_percent", "102.end_percent", "71.anchor_offset",
             "71.color_match", "71.color_match_strength": self = .blocking
        case "sparseAttention", "flexAttention", "sageAttention", "int8Backend",
             "41.weight_dtype", "300.sparse_attention": self = .attention
        case _ where id.hasPrefix("300.sol_"): self = .attention
        case "49.preset.lora", "192.labels", "140.latent_upscale.model", "140.pixel_upscale.dit",
             "140.pixel_upscale.vae", "140.interpolation.model", "111.model":
            self = .hidden
        default:
            switch id.prefix(while: { $0 != "." }) {
            case "52", "206", "215:205": self = .attention
            case "27", "41", "50", "87", "101", "127", "155", "190", "191", "300", "301":
                self = .hidden
            default: self = id.hasSuffix(".crf") ? .hidden : .receipt
            }
        }
    }
}

struct ShotAdvancedControls: View {
    let section: ShotFieldSection
    @Binding var plan: ShotPlan

    static let graph = try? ShotPlan.graph()

    static func fields(in section: ShotFieldSection, plan: ShotPlan, graph: H3CockpitGraph) -> [H3CockpitField] {
        ShotPlan.catalog?.fields
            .filter { ShotFieldSection(id: $0.id) == section && plan.isVisible($0, graph: graph) } ?? []
    }

    var body: some View {
        if let graph = Self.graph {
            ForEach(Self.fields(in: section, plan: plan, graph: graph)) { field in
                ShotControlEditor(
                    plan: $plan,
                    graph: graph,
                    field: field,
                    info: section == .references ? ShotStepHelp.referenceLabels : nil
                )
            }
        }
    }
}

struct ShotSpeedSettings: View {
    @Binding var plan: ShotPlan
    let custom: Bool
    let readOnly: Bool
    @State private var presented = false

    var body: some View {
        Button("Speed settings") { presented = true }
            .buttonStyle(.link)
            .font(.caption)
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 10) {
                    ShotColumnHeading("Speed settings", help: ShotStepHelp.sampling)
                    Group {
                        if custom { ShotAdvancedControls(section: .speed, plan: $plan) }
                        ShotAdvancedControls(section: .speedModifiers, plan: $plan)
                    }.disabled(readOnly)
                }
                .textFieldStyle(.roundedBorder)
                .padding()
                .frame(width: 350)
            }
    }
}

extension ShotSetupStep {
    var nagSwitch: some View {
        HStack(spacing: 1) {
            Text("Negative Guidance").font(.callout.weight(.semibold)).fixedSize()
            ShotInfo(ShotStepHelp.negative)
            branchSwitch(.nag, title: "NAG")
        }
    }

    var nagStrength: some View {
        HStack(spacing: 2) {
            Text("Strength").font(.caption2).fixedSize()
            weightField("Strength", id: ShotFieldSection.nagStrength).frame(width: 30)
        }
        .disabled(!plan.branches.contains(.nag) || store.isReadOnly)
    }

    private func branchSwitch(_ branch: H3CockpitGraph.Branch, title: String) -> some View {
        Toggle(title, isOn: Binding(get: { plan.branches.contains(branch) }, set: { enabled in
            if enabled { plan.branches.insert(branch) } else { plan.branches.remove(branch) }
        }))
        .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(InstantPrint.developer)
        .disabled(store.isReadOnly)
    }

    @ViewBuilder private func weightField(_ title: String, id: String) -> some View {
        if let field = ShotPlan.catalog?.fields.first(where: { $0.id == id }),
           let graph = ShotAdvancedControls.graph {
            ShotControlEditor(plan: $plan, graph: graph, field: field, title: title, inline: true)
        }
    }

    @ViewBuilder var advancedGeneration: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Text("Seed").font(.callout.weight(.semibold))
                ShotInfo(ShotStepHelp.seed)
            }
            TextField("Random", text: Binding(get: { plan.fixedSeed.map(String.init) ?? "" }, set: { text in
                if text.isEmpty {
                    plan.fixedSeed = nil
                } else if let value = Int(text), value >= 0 {
                    plan.fixedSeed = value
                }
            }))
            .accessibilityLabel("Seed")
        }
        HStack(spacing: 4) {
            Text("FETA").font(.callout.weight(.semibold)).fixedSize()
            ShotInfo(ShotStepHelp.feta)
            branchSwitch(.feta, title: "FETA")
            Spacer()
            weightField("FETA weight", id: ShotFieldSection.fetaWeight).frame(width: 54)
                .disabled(!plan.branches.contains(.feta))
        }
        .disabled(shot.model == .ltx25)
        DisclosureGroup("Attention and precision") {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    "Turn Sol and Flex off for dense attention. Check the H3 worker supports your settings."
                )
                .font(.caption).foregroundStyle(.secondary)
                ShotAdvancedControls(section: .attention, plan: $plan)
            }
        }
        .disabled(shot.model == .ltx25)
    }
}
