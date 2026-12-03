import ConceptCore
import SwiftUI

/// Both structured widgets keep the original row objects, including keys the node owns.
struct CockpitRowEditor: View {
    @Bindable var run: H3CockpitRun
    let field: H3CockpitField

    @State private var choosingAdapter: Int?

    private var adapters: Bool {
        field.kind == .loras
    }

    private var rows: [JSONValue] {
        let value = run.value(for: field)
        if adapters { return value?.objectValue?["__value__"]?.arrayValue ?? value?.arrayValue ?? [] }
        return value?.stringValue.flatMap { try? JSONValue(parsing: $0).arrayValue } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rows.indices), id: \.self) { index in
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text((adapters ? "Adapter " : "Shot ") + String(index + 1)).font(.caption.bold())
                        Spacer()
                        Button("Move up", systemImage: "arrow.up") { move(index, to: index - 1) }
                            .disabled(index == 0)
                        Button("Move down", systemImage: "arrow.down") { move(index, to: index + 1) }
                            .disabled(index + 1 == rows.count)
                        Button("Remove row", systemImage: "minus.circle") {
                            var list = rows
                            guard list.indices.contains(index) else { return }
                            list.remove(at: index)
                            save(list)
                        }
                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    if adapters { adapter(index) } else { shot(index) }
                }
                .padding(9).background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
            }
            Button(adapters ? "Add LoRA" : "Add shot", systemImage: "plus") {
                let item: JSONObject = adapters ?
                    ["name": .string(""), "active": .bool(true), "strength": .double(1), "clipStrength": .double(1)] :
                    ["text": .string(""), "seed_offset": .int(0), "seconds": .int(0)]
                save(rows + [.object(item)])
            }.controlSize(.small)
        }
    }

    @ViewBuilder private func adapter(_ index: Int) -> some View {
        let name = string(index, "name")
        HStack {
            TextField("LoRA name on pod", text: name).textFieldStyle(.roundedBorder)
            if !run.availableLoRAs.isEmpty {
                Button("Browse LoRAs", systemImage: "list.bullet") { choosingAdapter = index }
                    .labelStyle(.iconOnly)
                    .popover(isPresented: Binding(
                        get: { choosingAdapter == index },
                        set: { if !$0 { choosingAdapter = nil } }
                    )) {
                        CockpitChoiceList(title: "LoRAs on the pod", options: run.availableLoRAs) {
                            name.wrappedValue = $0
                            choosingAdapter = nil
                        }
                    }
            }
        }
        HStack {
            Toggle("Enabled", isOn: Binding(
                get: { item(index)["active"]?.boolValue ?? true },
                set: { set(index, "active", .bool($0)) }
            ))
            Spacer()
            labeledNumber("Model", binding: decimal(index, "strength", fallback: 1))
            labeledNumber("CLIP", binding: decimal(index, "clipStrength", fallback: 1))
        }
    }

    @ViewBuilder private func shot(_ index: Int) -> some View {
        if field.address?.node == "236", index < 3 {
            Text("Prompt supplied by the scene writer.").font(.caption).foregroundStyle(.secondary)
        } else {
            TextField("Shot prompt", text: string(index, "text"), axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2 ... 8)
        }
        TextField("Negative prompt", text: string(index, "negative"), axis: .vertical)
            .textFieldStyle(.roundedBorder)
        HStack {
            labeledNumber("Seconds", binding: decimal(index, "seconds", fallback: 0))
                .help("Zero uses the duration from Shot Settings.")
            Text("Seed offset").font(.caption)
            TextField(
                "Seed offset",
                value: Binding(
                    get: { item(index)["seed_offset"]?.intValue ?? 0 },
                    set: { set(index, "seed_offset", .int($0)) }
                ),
                format: .number.grouping(.never)
            )
            .textFieldStyle(.roundedBorder).frame(maxWidth: 88)
        }
    }

    private func labeledNumber(_ label: String, binding: Binding<Double>) -> some View {
        HStack(spacing: 4) {
            Text(label).font(.caption)
            TextField(label, value: binding, format: .number.precision(.fractionLength(0 ... 5)))
                .textFieldStyle(.roundedBorder).frame(maxWidth: 78)
        }
    }

    private func item(_ index: Int) -> JSONObject {
        let list = rows
        return list.indices.contains(index) ? list[index].objectValue ?? [:] : [:]
    }

    private func string(_ index: Int, _ key: String) -> Binding<String> {
        Binding(get: { item(index)[key]?.stringValue ?? "" }, set: { set(index, key, .string($0)) })
    }

    private func decimal(_ index: Int, _ key: String, fallback: Double) -> Binding<Double> {
        Binding(
            get: { item(index)[key]?.doubleValue ?? item(index)[key]?.stringValue.flatMap(Double.init) ?? fallback },
            set: { set(index, key, .double($0)) }
        )
    }

    private func set(_ index: Int, _ key: String, _ value: JSONValue) {
        var list = rows
        guard list.indices.contains(index), var row = list[index].objectValue else { return }
        row[key] = value
        list[index] = .object(row)
        save(list)
    }

    private func move(_ index: Int, to other: Int) {
        var list = rows
        guard list.indices.contains(index), list.indices.contains(other) else { return }
        list.swapAt(index, other)
        save(list)
    }

    private func save(_ rows: [JSONValue]) {
        let contents = JSONValue.array(rows)
        if adapters {
            var wrapper = run.value(for: field)?.objectValue ?? [:]
            wrapper["__value__"] = contents
            run.setValue(.object(wrapper), for: field)
        } else { run.setValue(.string(contents.pythonDumps()), for: field) }
    }
}
