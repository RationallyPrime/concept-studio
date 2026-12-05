import SwiftUI

struct WelcomeView: View {
    @Bindable var session: StudioSession
    @State private var showRetainedComputer = false
    @State private var showRetainedH3 = false
    @State private var showNewHub = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            panel
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if session.gpu.hasRunningPod { retainedComputer }
                    if let rental = session.cockpitPodRental, rental.mayBeBilling { retainedH3(rental) }
                    if !session.gpu.strayPods.isEmpty { reconciledComputers }
                    StudioSection(
                        title: "What are you making today?",
                        subtitle: "Adapters go into a library every project can use. "
                            + "Scenes live in a project, next to its Cast & World."
                    ) {
                        HStack(alignment: .top, spacing: 16) {
                            door(
                                "Train an adapter",
                                symbol: "photo.stack",
                                detail:
                                "Teach a model a person, outfit, style or movement from your photos or clips."
                            ) {
                                if let url = ProjectAccess.chooseNewProject() { session.createProject(at: url) }
                            }
                            door(
                                "Start a scene",
                                symbol: "film.stack",
                                detail:
                                "Pick a project or start one, then plan shots with its cast and locations."
                            ) {
                                session.showingNewScene = true
                            }
                        }
                        .disabled(session.busy)
                        Button("Train from a Hugging Face dataset…") { showNewHub = true }
                            .disabled(session.busy)
                    }
                    Divider()
                    demoStrip
                    if session.busy { ProgressView(session.message) }
                }
                .frame(maxWidth: 860, alignment: .leading)
                .padding(.horizontal, 40).padding(.top, 58).padding(.bottom, 40)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .background(InstantPrint.ground)
        }
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $showNewHub) { NewHubProjectSheet(session: session) }
        .sheet(isPresented: $showRetainedH3) {
            if let rental = session.cockpitPodRental { CockpitPodRentalSheet(rental: rental) }
        }
        .sheet(isPresented: $showRetainedComputer) {
            VStack(alignment: .leading, spacing: 20) {
                Text("Cloud GPU").font(.title2.bold())
                GPUJourneyView(session: session, step: .pods)
                Button("Close controls") { showRetainedComputer = false }
                    .keyboardShortcut(.cancelAction)
            }.padding(28).frame(minWidth: 850, minHeight: 650)
                .tint(StudioStyle.accent)
        }
    }

    /// Recently opened folders and app-wide controls stay available beside both entry points.
    private var panel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 38).contentShape(Rectangle()).gesture(WindowDragGesture())
            Text("ConceptStudio").font(InstantPrint.display(size: 30)).foregroundStyle(InstantPrint.frameText)
                .accessibilityAddTraits(.isHeader).padding(.horizontal, 26).padding(.top, 22)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Recent").font(.headline).foregroundStyle(InstantPrint.frameMuted)
                        .accessibilityAddTraits(.isHeader)
                    if session.recentPaths.isEmpty {
                        Text("Folders you open appear here.").font(.callout).foregroundStyle(InstantPrint.frameMuted)
                    } else { recentProjects }
                }
                .padding(.horizontal, 26).padding(.vertical, 22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                if let url = ProjectAccess.chooseFolder(prompt: "Open folder") { session.openProject(url: url) }
            } label: { panelAction("Open a folder…", symbol: "folder") }
                .buttonStyle(.plain).disabled(session.busy)
            Rectangle().fill(InstantPrint.frameRule).frame(height: 1)
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    session.prepareGPUStep()
                    showRetainedComputer = true
                } label: { panelAction("Cloud GPU", symbol: "server.rack") }
                    .buttonStyle(.plain)
                    .help("Manage cloud GPUs and kept storage, with or without a project.")
                SettingsLink { panelAction("Accounts & settings", symbol: "gearshape") }
                    .buttonStyle(.plain)
                    .help("Connect captioning, publishing and training accounts.")
                Button { openWindow(id: "help") } label: { panelAction("Help", symbol: "questionmark.circle") }
                    .buttonStyle(.plain)
                    .help("Read the training explanation or look up a term.")
            }
            .padding(.vertical, 10)
        }
        .frame(width: 330)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(InstantPrint.frame)
    }

    private func panelAction(_ title: String, symbol: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 16, weight: .light)).frame(width: 26)
            Text(title).font(.system(size: 14))
        }
        .foregroundStyle(InstantPrint.frameItem)
        .padding(.leading, 26)
        .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// A strip of the demo's prints: what a project looks like, one click away.
    private var demoStrip: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("The demo project").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("24 synthetic photos of one fictional person, NORA7, with prepared captions and simulated training.")
                .foregroundStyle(StudioStyle.supportingText).fixedSize(horizontal: false, vertical: true)
            Button { session.useDemo() } label: { HStack(spacing: 12) {
                ForEach(demoPrints, id: \.self) { url in
                    VStack(spacing: 0) {
                        TrainingTargetPreview(url: url, fill: true).frame(height: 118).frame(maxWidth: .infinity)
                            .clipped()
                        Text(url.lastPathComponent).font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(InstantPrint.ink).lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 3).padding(.top, 7).padding(.bottom, 9)
                    }
                    .padding([.horizontal, .top], 5)
                    .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 4))
                    .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
                    .environment(\.colorScheme, .light)
                }
            }.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .disabled(session.busy || session.gpu.hasRunningPod || session.gpu.isBusy)
                .help("Open the demo project")
                .accessibilityLabel("Open the demo project")
        }
    }

    private var demoPrints: [URL] {
        guard let folder = Bundle.module.url(forResource: "Demo", withExtension: nil)?
            .appendingPathComponent("images")
        else { return [] }
        return ["window", "autumn-park", "cafe", "beach", "brick-wall"]
            .map { folder.appendingPathComponent("\($0).jpg") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func door(_ title: String, symbol: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: symbol).font(.system(size: 28, weight: .light))
                Text(title).font(.title2.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 170, maxHeight: .infinity, alignment: .topLeading)
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(InstantPrint.rule) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var retainedComputer: some View {
        StudioSection(title: "A cloud GPU is still running") {
            HStack {
                Text(retainedCost).font(.headline).monospacedDigit()
                Spacer()
                Button("Open cloud GPU controls") { showRetainedComputer = true }
                    .help("Shows the provider status, hourly cost and stop controls for this running cloud GPU.")
                Button(session.isStoppingCloudWork ? "Stopping…" : "Stop everything", systemImage: "stop.circle") {
                    session.requestStopEverything()
                }.disabled(session.isStoppingCloudWork)
            }
            Text(session.gpu.message).font(.callout)
            Text("Stop this cloud GPU before starting a different project or demo.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
    }

    private func retainedH3(_ rental: CockpitPodRental) -> some View {
        StudioSection(title: "Retained H3 rental") {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    if !rental.status.isEmpty { Text(rental.status).font(.headline) }
                    if let rate = rental.hourlyRate { Text(StudioMoney.perHour(rate)).monospacedDigit() }
                }
                Spacer()
                Button("Manage H3 rental…") { showRetainedH3 = true }
                if !session.gpu.hasRunningPod {
                    Button(session.isStoppingCloudWork ? "Stopping…" : "Stop everything", systemImage: "stop.circle") {
                        session.requestStopEverything()
                    }.disabled(session.isStoppingCloudWork)
                }
            }
            if let problem = rental.problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
        }
    }

    /// Cloud GPUs this app created that the provider still lists, though this Mac had lost their record.
    private var reconciledComputers: some View {
        StudioSection(
            title: "Found running cloud GPUs from an earlier session",
            subtitle: "ConceptStudio created these, but this Mac had lost track of them. They are still billing."
        ) {
            ForEach(session.gpu.strayPods) { pod in
                HStack(spacing: 12) {
                    Image(systemName: "server.rack").foregroundStyle(StudioStyle.accent)
                    Text(pod.name ?? pod.id).fontWeight(.medium).textSelection(.enabled)
                    Text("\(pod.status.capitalized) · \(StudioMoney.perHour(pod.cost))")
                        .foregroundStyle(StudioStyle.supportingText).monospacedDigit()
                    Spacer()
                    Button("Stop", systemImage: "stop.circle") { Task { await session.gpu.stopStrayPod(id: pod.id) } }
                        .disabled(session.gpu.isStopping)
                }
            }
        }
    }

    private var retainedCost: String {
        let spent = "\(session.gpu.estimatedSpendText) estimated since creation"
        guard let rate = session.gpu.pod?.cost, rate > 0 else { return spent }
        return "\(StudioMoney.perHour(rate)) · \(spent)"
    }

    private var recentProjects: some View {
        VStack(spacing: 0) {
            ForEach(session.recentPaths, id: \.self) { path in
                HStack(spacing: 12) {
                    Button { session.openRecent(path) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").foregroundStyle(InstantPrint.frameItem)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(URL(fileURLWithPath: path).lastPathComponent).fontWeight(.medium)
                                Text(RecentProjects.parentLabel(path))
                                    .font(.caption).foregroundStyle(InstantPrint.frameMuted)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption)
                                .foregroundStyle(InstantPrint.frameMuted)
                        }.padding(.vertical, 10).contentShape(Rectangle())
                            .accessibilityElement(children: .combine)
                    }.buttonStyle(.plain).help(path).disabled(session.busy)
                    Button("Remove from recent projects", systemImage: "xmark") {
                        session.forgetRecent(path)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .help("Remove from recent projects")
                    .accessibilityLabel(
                        "Remove \(URL(fileURLWithPath: path).lastPathComponent) from recent projects"
                    )
                }
            }
        }
        .foregroundStyle(InstantPrint.frameText)
    }
}
