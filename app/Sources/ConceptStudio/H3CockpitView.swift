import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct H3CockpitView: View {
    @Bindable var run: H3CockpitRun
    @State private var confirmingForget = false
    @State private var player: AVPlayer?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                StudioSection(title: "ComfyUI render pod") {
                    TextField(
                        "ComfyUI server URL",
                        text: $run.server,
                        prompt: Text("https://your-pod-8188.proxy.runpod.net")
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(run.working)
                    Text(
                        "Connect to your H3 ComfyUI pod or its local SSH tunnel."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if let inputs = Binding($run.inputs) {
                    StudioSection(title: "Take") {
                        Text("Scene").font(.headline)
                        TextEditor(text: inputs.scene)
                            .font(.body).padding(5).frame(minHeight: 90)
                            .background(RoundedRectangle(cornerRadius: 6).stroke(.secondary.opacity(0.4)))
                            .accessibilityLabel("Scene")
                        HStack(alignment: .top, spacing: 20) {
                            VStack(alignment: .leading) {
                                Text("Seconds per shot")
                                TextField("Seconds per shot", value: inputs.seconds, format: .number)
                                    .textFieldStyle(.roundedBorder).frame(width: 110)
                            }
                            VStack(alignment: .leading) {
                                Text("Shots")
                                Stepper(value: inputs.shotCount, in: H3CockpitGraph.shotCountRange) {
                                    Text(inputs.shotCount.wrappedValue.formatted())
                                }
                            }
                            VStack(alignment: .leading) {
                                Text("Seed")
                                TextField("Seed", value: inputs.seed, format: .number.grouping(.never))
                                    .textFieldStyle(.roundedBorder).frame(width: 180)
                            }
                        }
                    }
                    .disabled(run.working || run.hasPending)
                } else {
                    StudioNotice(
                        "Choose H3-Cockpit-organized-for-the-app.json to load your saved cockpit."
                    )
                }
                HStack {
                    if run.inputs != nil, !run.hasPending {
                        Button("Render Take", systemImage: "play.fill") { run.render() }
                            .buttonStyle(.borderedProminent)
                            .disabled(run.working || run.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if run.hasPending {
                        if run.working, run.promptID != nil {
                            Button("Pause Tracking", systemImage: "pause") { run.pause() }
                                .help("The take keeps running on ComfyUI.")
                        } else if !run.working {
                            Button("Check Take", systemImage: "arrow.clockwise") { run.resume() }
                                .buttonStyle(.borderedProminent)
                            Button("Forget Pending Take…") { confirmingForget = true }
                        }
                    }
                    Spacer()
                    Button("Choose Cockpit Graph…", systemImage: "doc") { chooseGraph() }
                        .disabled(run.working || run.hasPending)
                }
                if !run.status.isEmpty {
                    HStack {
                        if run.working { ProgressView().controlSize(.small) }
                        Text(run.status)
                    }
                }
                if let id = run.promptID, let server = run.pendingServer {
                    Text("ComfyUI job \(id) · \(server)").font(.caption).textSelection(.enabled)
                }
                if !run.problem.isEmpty { StudioNotice(run.problem, symbol: "exclamationmark.triangle") }
                if let movie = run.movie {
                    StudioSection(title: "Rendered take") {
                        VideoPlayer(player: player).aspectRatio(16 / 9, contentMode: .fit)
                            .task(id: movie) {
                                player?.pause()
                                player = AVPlayer(url: movie)
                            }
                            .onDisappear { player?.pause(); player = nil }
                        Button("Reveal Movie in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([movie])
                        }
                    }
                }
            }
            .padding(24)
        }
        .alert("Forget this pending take?", isPresented: $confirmingForget) {
            Button("Forget", role: .destructive) { run.forget() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the local tracking receipt. ComfyUI can still finish the take on the pod.")
        }
    }

    private func chooseGraph() {
        let panel = NSOpenPanel()
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Cockpit Graph"
        if panel.runModal() == .OK, let url = panel.url { run.installGraph(url) }
    }
}
