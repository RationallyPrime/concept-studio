import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

struct CockpitStationFields: View {
    let session: StudioSession
    @Bindable var run: H3CockpitRun
    let station: H3CockpitStation
    let advanced: Bool
    @State private var expanded = Set<String>()
    @State private var filter = ""
    private let deckFields = ["manualPrompts", "127.scene", "35.shots_json", "18.seconds", "27.shot_count", "15.seed"]

    private var sections: [String] {
        station.fields.map(\.section).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// The hosted writer's model, beside the scene it writes from while that writer is in use.
    private var deckWriter: H3CockpitField? {
        guard station.id == "prompts", !run.usesCockpitQueue,
              let field = run.field(CockpitWriterPicker.fieldID), run.isVisible(field) else { return nil }
        return field
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if station.id == "prompts" {
                VStack(alignment: .leading, spacing: 12) {
                    if let mode = run.field("manualPrompts") {
                        HStack {
                            Picker("Prompt source", selection: Binding(
                                get: { run.branches.contains(.manualPrompts) },
                                set: { run.setValue(.bool($0), for: mode) }
                            )) {
                                Text("Scene writer").tag(false)
                                Text("My shot prompts").tag(true)
                            }
                            .pickerStyle(.segmented).fixedSize().disabled(run.working || run.hasPending)
                            .help(mode.help)
                            CockpitHelpButton(session: session, station: station, field: mode, value: run.value(for:))
                        }
                    }
                    if let brief = run.field(run.branches.contains(.manualPrompts) ? "35.shots_json" : "127.scene") {
                        control(brief)
                    }
                    if !run.branches.contains(.manualPrompts) {
                        if run.usesCockpitQueue {
                            Text("Prepare editable prompts with your shot prompt model before rendering. "
                                + "The ComfyUI writer settings below apply only to your own server.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            if let deckWriter { control(deckWriter) }
                            Text(run.writerSummary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(["18.seconds", "27.shot_count", "15.seed"], id: \.self) { id in
                            if let field = run
                                .field(id) { control(field).frame(maxWidth: .infinity, alignment: .leading) }
                        }
                    }
                }
                .padding(16).background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.secondary.opacity(0.22)) }
            }
            if advanced, station.fields.count > 15 {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Find a control in " + station.title, text: $filter)
                        .textFieldStyle(.plain)
                    if !filter.isEmpty {
                        Button("Clear search", systemImage: "xmark.circle.fill") { filter = "" }.labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                .padding(8).background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }
            ForEach(advanced ? sections : [], id: \.self) { section in
                let fields = station.fields.filter {
                    $0.section == section && $0.kind != .stage && $0
                        .id != "155.text" && (station.id != "prompts" || !deckFields.contains($0.id)) &&
                        $0.id != deckWriter?.id && run
                        .isVisible($0) && (filter.isEmpty || $0.label.localizedCaseInsensitiveContains(filter)
                            || section.localizedCaseInsensitiveContains(filter))
                }
                if !fields.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            if expanded.contains(section) { expanded.remove(section) } else { expanded.insert(section) }
                        } label: {
                            HStack {
                                Text(section).font(.headline)
                                Spacer()
                                Image(systemName: expanded.contains(section) || !filter
                                    .isEmpty ? "chevron.down" : "chevron.right")
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            .padding(12).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if expanded.contains(section) || !filter.isEmpty {
                            Divider()
                            VStack(alignment: .leading, spacing: 14) { ForEach(fields) { field in control(field) } }
                                .padding(14)
                        }
                    }
                    .background(.background, in: RoundedRectangle(cornerRadius: 9))
                    .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.secondary.opacity(0.22)) }
                }
            }
        }
        .onAppear { if let first = sections.first, station.id != "prompts" { expanded.insert(first) } }
    }

    private func control(_ field: H3CockpitField) -> some View {
        CockpitFieldEditor(session: session, station: station, field: field, run: run)
    }
}

private struct CockpitFieldEditor: View {
    let session: StudioSession
    let station: H3CockpitStation
    let field: H3CockpitField
    @Bindable var run: H3CockpitRun

    private var value: JSONValue? {
        run.value(for: field)
    }

    private var locked: Bool {
        run.working || run.hasPending || run.loadingServer
    }

    private var text: Binding<String> {
        Binding(
            get: { value?.stringValue ?? "" },
            set: { run.setValue(.string($0), for: field) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(field.label).font(.callout.weight(.medium))
                CockpitHelpButton(session: session, station: station, field: field, value: run.value(for:))
                Spacer(minLength: 4)
                if field.kind == .branch || field.kind == .toggle {
                    Toggle(field.label, isOn: Binding(
                        get: { value?.boolValue ?? false },
                        set: { run.setValue(.bool($0), for: field) }
                    ))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(locked)
                }
            }
            editor.disabled(locked)
            if field.id == "41.unet_name",
               let licence = session.gpu.modelTable.nativeRecipeRow(.minimaxH3)?.firstUseLicence {
                ModelLicenceNotice(licence: licence)
            }
        }
        .help(field.help)
    }

    @ViewBuilder private var editor: some View {
        switch field.kind {
        case .toggle, .branch: EmptyView()
        case .multiline:
            TextEditor(text: text).font(.body).frame(minHeight: field.id == "127.scene" ? 80 : 55)
                .padding(4).overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.secondary.opacity(0.35)) }
                .accessibilityLabel(field.label)
        case .integer, .decimal:
            CockpitNumberEditor(field: field, value: value, run: run)
        case .stage:
            Picker(field.label, selection: Binding(get: { run.stage }, set: { run.selectStage($0) })) {
                ForEach(H3CockpitGraph.Stage.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        case .choice, .modelFile:
            if run.usesCockpitQueue, field.address?.node == "192", field.address?.input.hasPrefix("item_") == true {
                HStack {
                    menu
                    Button("Choose RefPack…", systemImage: "folder") { upload() }.disabled(run.demo)
                }
            } else { menu }
        case .text:
            if field.id == CockpitWriterPicker.fieldID, !run.demo {
                CockpitWriterPicker(session: session, title: field.label, model: text)
            } else {
                TextField(field.label, text: text).textFieldStyle(.roundedBorder)
            }
        case .image, .video, .audio:
            HStack {
                menu
                Button(run.usesCockpitQueue ? "Choose file…" : "Upload…", systemImage: "folder") { upload() }
                    .help(run.usesCockpitQueue ? "Keep a copy in this project until you send the job."
                        : "Upload a file from this Mac to your ComfyUI server.")
                    .disabled(run.demo)
            }
        case .loras, .shotPrompts:
            CockpitRowEditor(run: run, field: field)
            if run.usesCockpitQueue, field.kind == .loras {
                Button("Choose LoRA…", systemImage: "folder") { upload() }.disabled(run.demo)
            }
        }
    }

    @ViewBuilder private var menu: some View {
        let options = run.choices(for: field)
        let current = text.wrappedValue
        if field.kind != .choice || options.count > 35 {
            CockpitFileMenu(
                title: field.label,
                options: options,
                selection: text,
                connected: run.connectedServer == run.server, local: run.usesCockpitQueue,
                label: field.optionTitle
            )
        } else {
            Picker(field.label, selection: text) {
                if !options.contains(current) { Text(field.optionTitle(current)).tag(current) }
                ForEach(options, id: \.self) { Text(field.optionTitle($0)).tag($0) }
            }.labelsHidden()
        }
    }

    private func upload() {
        let panel = NSOpenPanel()
        if field.address?.node == "192" || field.kind == .loras {
            panel.allowedContentTypes = [UTType(filenameExtension: "safetensors") ?? .data]
        } else {
            panel.allowedContentTypes = field.kind == .image ? [.image] : field.kind == .video ? [.movie] : [.audio]
        }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = run.usesCockpitQueue ? "Use in project" : "Upload to ComfyUI"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if run.usesCockpitQueue {
            do {
                run.problem = ""
                try run.retainCockpitInput(url, field: field)
            } catch { run.problem = error.localizedDescription }
        } else { Task { await run.upload(url, for: field) } }
    }
}

struct CockpitFileMenu: View {
    let title: String
    let options: [String]
    @Binding var selection: String
    let connected: Bool
    var local = false
    let label: (String) -> String
    @State private var showing = false
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                search = ""
                showing = true
            } label: {
                HStack {
                    Text(selection.isEmpty ? "Choose…" : label(selection)).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
            }
            .disabled(options.isEmpty)
            .accessibilityLabel(title)
            .accessibilityValue(label(selection))
            .popover(isPresented: $showing) {
                VStack(alignment: .leading) {
                    Text(title).font(.headline)
                    TextField("Filter choices", text: $search)
                    List(
                        options.filter { search.isEmpty || label($0).localizedCaseInsensitiveContains(search) },
                        id: \.self
                    ) { option in
                        Button(label(option)) {
                            selection = option
                            showing = false
                        }.buttonStyle(.plain)
                    }
                }.padding(12).frame(width: 340, height: 300)
            }
            if options.isEmpty && !local {
                Text(connected ? "The server lists no choices." : "Connect to ComfyUI to see available choices.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if connected || local, !selection.isEmpty, !options.contains(selection) {
                Text(local ? "Choose a file in this project." : "This selection is unavailable on your server.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct CockpitNumberEditor: View {
    let field: H3CockpitField
    let value: JSONValue?
    let run: H3CockpitRun

    private var minimum: Double {
        if field.id == "18.seconds",
           !run.branches.contains(.manualPrompts) { return H3CockpitGraph.secondsRange.lowerBound }
        if field.id == "15.seed" { return 0 }
        return field.minimum ?? -Double.greatestFiniteMagnitude
    }

    private var maximum: Double {
        if !run.branches.contains(.manualPrompts) {
            if field.id == "18.seconds" { return H3CockpitGraph.secondsRange.upperBound }
            if field.id == "27.shot_count" { return Double(H3CockpitGraph.shotCountRange.upperBound) }
        }
        return field.maximum ?? Double.greatestFiniteMagnitude
    }

    var body: some View {
        HStack(spacing: 8) {
            if field.kind == .integer {
                let range = (Int(exactly: minimum) ?? Int.min) ... (Int(exactly: maximum) ?? Int.max)
                let number = Binding<Int>(
                    get: { value?.intValue ?? 0 },
                    set: { run.setValue(.int(min(max($0, range.lowerBound), range.upperBound)), for: field) }
                )
                TextField(field.label, value: number, format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 170)
                Stepper(field.label, onIncrement: {
                    if number.wrappedValue < range.upperBound { number.wrappedValue += 1 }
                }, onDecrement: {
                    if number.wrappedValue > range.lowerBound { number.wrappedValue -= 1 }
                }).labelsHidden()
            } else {
                let number = Binding<Double>(
                    get: { value?.doubleValue ?? 0 },
                    set: { run.setValue(.double(min(max($0, minimum), maximum)), for: field) }
                )
                TextField(field.label, value: number, format: .number.precision(.fractionLength(0 ... 8)))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 170)
                Stepper(
                    field.label,
                    onIncrement: { number.wrappedValue += field.step ?? 0.1 },
                    onDecrement: { number.wrappedValue -= field.step ?? 0.1 }
                ).labelsHidden()
            }
        }
    }
}
