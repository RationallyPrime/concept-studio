import AVKit
import SwiftUI

extension H3CockpitGraph.Stage {
    var title: String {
        switch self {
        case .all: "Generate, enhance & assemble"
        case .generateOnly: "Generate only"
        case .enhanceOnly: "Enhance only"
        case .assembleOnly: "Assemble only"
        case .enhanceAndAssemble: "Enhance & assemble"
        case .generateAndEnhance: "Generate & enhance"
        case .generateAndAssemble: "Generate & assemble"
        case .gptImageOnly: "Generate image plate"
        }
    }
}

struct H3CockpitView: View {
    let session: StudioSession
    @Bindable var run: H3CockpitRun
    @AppStorage("ConceptStudio.cockpitAdvanced") private var advanced = false
    @State private var connectionShown = false
    @State private var showsRental = false
    @State private var compactBar = true
    @State private var confirmingForget = false
    @State private var confirmingPlate = false
    @State private var confirmingReset = false

    private var station: H3CockpitStation? {
        run.catalog?.stations.first(where: { $0.id == (advanced ? run.selectedStationID : "prompts") })
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                if advanced {
                    stationRail
                    Divider()
                }
                if let station {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(station.title).font(InstantPrint.display(size: 27))
                                    .accessibilityAddTraits(.isHeader)
                                Spacer()
                                CockpitHelpButton(session: session, station: station, value: run.value(for:))
                                Toggle("Advanced", isOn: $advanced)
                                    .toggleStyle(.switch).controlSize(.small)
                                    .help("Show the workflow stations and additional controls.")
                                    .onChange(of: advanced) { _, enabled in
                                        if !enabled { run.selectedStationID = "prompts" }
                                    }
                            }
                            if advanced {
                                Text(station.summary).font(.callout).foregroundStyle(.secondary)
                            }
                            if station.id == "run" {
                                Menu("Project defaults", systemImage: "slider.horizontal.3") {
                                    Button("Load defaults from H3 workflow…") {
                                        let panel = NSOpenPanel()
                                        panel.allowedContentTypes = [.json]
                                        panel.allowsMultipleSelection = true
                                        panel.message = "Choose the API export. Also choose the workflow saved with "
                                            + "it to keep the settings of bypassed nodes."
                                        panel.prompt = "Use for This Project"
                                        if panel.runModal() == .OK, !panel.urls.isEmpty { run.installGraph(panel.urls) }
                                    }.disabled(run.demo)
                                    Button("Restore built-in workflow defaults…") { confirmingReset = true }
                                }
                                .fixedSize().disabled(run.working || run.hasPending)
                                .help(
                                    "Replace this project’s controls with a saved preset for the same fixed workflow."
                                )
                            }
                            CockpitStationFields(session: session, run: run, station: station, advanced: advanced)
                            if ["prompts", "monitoring", "run"].contains(station.id) { resultPanel }
                        }
                        .frame(maxWidth: 1000, alignment: .leading)
                        .padding(22)
                    }
                    .id(station.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "Cockpit could not open",
                        systemImage: "movieclapper",
                        description: Text(run.problem)
                    )
                }
            }
            Divider()
            controls
        }
        .instantPrintGround()
        .alert("Forget this pending take?", isPresented: $confirmingForget) {
            Button("Forget", role: .destructive) { run.forget() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This clears local tracking. The job can still finish on the pod.") }
        .alert("Restore the built-in controls for this project?", isPresented: $confirmingReset) {
            Button("Restore Defaults") { run.restoreBuiltIn() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This replaces your station settings. Saved renders stay in the project.") }
        .alert("Send the plate request?", isPresented: $confirmingPlate) {
            Button("Generate Plate") { submitOrRent() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "The pod sends your prompt to its image provider. A new plate can incur a generation charge."
            )
        }
    }

    private var stationRail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(run.catalog?.stations ?? []) { item in
                    let selected = station?.id == item.id
                    Button {
                        run.selectedStationID = item.id
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: Self.symbol(for: item.id)).frame(width: 19)
                            Text(item.title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).frame(minHeight: 36)
                        .foregroundStyle(selected ? Color.white : .primary)
                        .background(
                            selected ? InstantPrint.selectedStep : .clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(item.summary)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 16)
        }
        .frame(width: 167).frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private static func symbol(for station: String) -> String {
        switch station {
        case "prompts": "rectangle.and.pencil.and.ellipsis"
        case "run": "slider.horizontal.3"
        case "engine": "cpu"
        case "patches": "dial.medium"
        case "conditioning": "photo.on.rectangle.angled"
        case "generation": "movieclapper"
        case "enhancement": "wand.and.stars"
        case "assembly": "film.stack"
        case "plates": "photo.artframe"
        default: "waveform.path.ecg"
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !run.problem.isEmpty { StudioNotice(run.problem, symbol: "exclamationmark.triangle") }
            if let original = run.pendingServer, original != run.server {
                HStack {
                    Text("Pending job on " + original).font(.caption).textSelection(.enabled)
                    Button("Use original server") { session.h3Rental().selectExistingServer(original, for: run) }
                        .disabled(run.working)
                }
            }
            if !run.status.isEmpty {
                HStack {
                    if run.working { ProgressView().controlSize(.small) }
                    Text(run.liveFeed.progress ?? run.status).font(.callout)
                    if !run.outputs.isEmpty, station?.id != "prompts", station?.id != "monitoring",
                       station?.id != "run" {
                        Button("View results") { run.selectedStationID = "prompts" }
                    }
                }
            }
            let layout = compactBar
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack {
                    CockpitPodRentalButton(session: session, run: run, showsRental: $showsRental)
                    Button {
                        connectionShown.toggle()
                    } label: {
                        Label(
                            run.server.isEmpty ? "Connect existing pod…" : "Connection",
                            systemImage: run.connectedServer == run.server ? "checkmark.circle" : "server.rack"
                        )
                    }
                    .disabled(run.demo)
                    .popover(isPresented: $connectionShown) { connection }
                    if let station {
                        CockpitHelpButton(session: session, station: station, directAsk: true, value: run.value(for:))
                    }
                }
                HStack {
                    Spacer(minLength: 0)
                    if run.hasPending {
                        if !run.working {
                            Button("Forget…") { confirmingForget = true }
                            Button("Check Take", systemImage: "arrow.clockwise") { run.resume() }
                        } else if run.promptID != nil {
                            Button("Pause Tracking") { run.pause() }.help("The job keeps running on the pod.")
                        }
                    } else {
                        if run.server.isEmpty || run.managedRental?.readyURL?.absoluteString == run.server {
                            Text("Take cap")
                            TextField("USD", value: $run.renderBudget, format: .currency(code: "USD"))
                                .frame(width: 70).accessibilityLabel("Maximum GPU cost for this take")
                        }
                        Menu(run.stage.title) {
                            ForEach(H3CockpitGraph.Stage.allCases, id: \.self) { stage in
                                Button(stage.title) { run.selectStage(stage) }
                            }
                        }
                        .fixedSize().disabled(run.working)
                        Button(run.stage == .gptImageOnly ? "Make Plate" : "Render", systemImage: "play.fill") {
                            if run.stage == .gptImageOnly || run.branches.contains(.gptImage) {
                                confirmingPlate = true
                            } else { submitOrRent() }
                        }
                        .buttonStyle(.borderedProminent).tint(InstantPrint.developerButton)
                        .disabled(run.demo || run.working || run.loadingServer || run.inputs == nil)
                        .help(
                            run
                                .demo ? "Open a production project to render on a GPU." :
                                "Queue the selected stages on the configured ComfyUI pod."
                        )
                    }
                }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 810 } action: { compactBar = $0 }
        .padding(.horizontal, 18).padding(.vertical, 11)
        .background(.bar)
    }

    private func submitOrRent() {
        if run.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || session.cockpitPodRental?.waitsForPod(at: run.server) == true {
            do {
                try run.queueRender()
                if session.compute.combinedRenderPod != nil { session.compute.jobs.ready() } else { showsRental = true }
            } catch { run.problem = error.localizedDescription }
        } else { run.render() }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Render pod").font(.headline)
            Text("Enter the URL of your running H3 ComfyUI server or local SSH tunnel.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("ComfyUI URL", text: Binding(
                get: { run.server }, set: { session.h3Rental().selectExistingServer($0, for: run) }
            ), prompt: Text("https://your-pod-8188.proxy.runpod.net"))
                .textFieldStyle(.roundedBorder).disabled(run.working || run.loadingServer)
            HStack {
                if run.loadingServer { ProgressView().controlSize(.small) }
                Spacer()
                Button("Connect") {
                    Task { await run.connect(); if run.connectedServer == run.server { connectionShown = false } }
                }
                .disabled(run.loadingServer || run.working || run.server.isEmpty)
            }
            if !run.problem.isEmpty { Text(run.problem).font(.callout).textSelection(.enabled) }
        }
        .padding(16).frame(width: 340)
    }

    @ViewBuilder private var resultPanel: some View {
        if run.liveFeed.hasPreview {
            H3CockpitLivePreview(feed: run.liveFeed).frame(maxHeight: 300)
        }
        if let id = run.promptID {
            Text("Queued job " + id).font(.caption.monospaced()).textSelection(.enabled)
        }
        if let report = run.lastReport {
            DisclosureGroup("Pod report") { Text(report).font(.callout).textSelection(.enabled) }
        }
        ForEach(run.outputs, id: \.self) { output in
            CockpitOutputView(output: output)
        }
    }
}

private struct CockpitOutputView: View {
    let output: URL
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading) {
            if CockpitComfyClient.isMovie(output.lastPathComponent) {
                VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit)
                    .task(id: output) { player?.pause(); player = AVPlayer(url: output) }
                    .onDisappear { player?.pause(); player = nil }
            } else {
                PhotoView(url: output, fill: false).frame(maxWidth: .infinity).frame(height: 220)
            }
            Button("Reveal in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([output])
            }
        }
    }
}
