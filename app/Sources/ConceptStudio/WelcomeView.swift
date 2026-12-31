import SwiftUI

struct WelcomeView: View {
    @Bindable var session: StudioSession
    var resolveRecent: (Data) throws -> URL = { try ProjectBookmark.resolve($0).url }
    @State private var showNewHub = false
    @State private var recents: [LauncherRecent] = []
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 0) {
            panel
            GeometryReader { size in
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline) {
                                Text("What are you making today?")
                                    .font(.system(size: 26, weight: .bold)).accessibilityAddTraits(.isHeader)
                                Spacer()
                                ScreenHelpButton(screen: .welcome)
                            }
                            Text(
                                "Adapters go into a library every project can use. "
                                    + "Scenes live in a project, next to its Cast & World."
                            )
                            .font(.system(size: 14)).foregroundStyle(StudioStyle.supportingText)
                        }
                        HStack(alignment: .top, spacing: 16) {
                            door(
                                "Train an adapter",
                                kind: .adapter,
                                media: "window",
                                detail: "Teach the model one person, outfit, style or motion "
                                    + "from your own photos or clips. About 30 photos, then an hour on a rented GPU."
                            ) {
                                if let url = ProjectAccess.chooseNewProject() { session.createProject(at: url) }
                            }
                            door(
                                "Start a scene",
                                kind: .production,
                                media: "rooftop",
                                detail: "Pick its project, or start one. "
                                    + "Plan shots, render takes with your cast & world, "
                                    + "and cut the chosen takes together."
                            ) {
                                session.showingNewScene = true
                            }
                        }.fixedSize(horizontal: false, vertical: true).disabled(session.busy)
                        VStack(alignment: .leading, spacing: 6) {
                            FilmSetupButton(session: session, label: "Set up your first take…")
                                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                            Text(FilmSetupView.price(for: .fl2va)).font(.callout)
                                .foregroundStyle(StudioStyle.supportingText)
                        }
                        Spacer(minLength: 12)
                        if session.busy { ProgressView(session.message) }
                        HStack(spacing: 10) {
                            Text("Demo").font(.system(size: 12, weight: .semibold))
                                .padding(.vertical, 3).padding(.horizontal, 8)
                                .background(InstantPrint.demo, in: Capsule()).foregroundStyle(InstantPrint.demoText)
                            Text("Try training an adapter with practice photos and simulated runs. "
                                + "Nothing is rented or charged.")
                                .foregroundStyle(StudioStyle.supportingText)
                            Spacer(minLength: 0)
                            Button { session.useDemo() } label: { Text("Open the demo").underline().bold() }
                                .buttonStyle(.plain)
                                .disabled(session.busy || session.gpu.hasRunningPod || session.gpu.isBusy)
                        }.font(.system(size: 13))
                    }
                    .padding(.horizontal, 40).padding(.top, 56).padding(.bottom, 32)
                    .frame(maxWidth: 960, minHeight: size.size.height, alignment: .topLeading)
                    .frame(maxWidth: .infinity)
                }
            }.instantPrintGround()
        }
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $showNewHub) { NewHubProjectSheet(session: session) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.hasStoppableCloudWork { ComputeWindowFooter(session: session, context: "Launcher") }
        }
        .task(id: session.recentPaths) { await loadRecents() }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Color.clear.frame(height: 34).contentShape(Rectangle()).gesture(WindowDragGesture())
            VStack(alignment: .leading, spacing: 3) {
                Text("ConceptStudio").font(.system(size: 22, weight: .bold)).accessibilityAddTraits(.isHeader)
                Text("Version \(StudioVersion.marketing)").font(.system(size: 13))
                    .foregroundStyle(InstantPrint.frameMuted)
            }
            Text("Recent").font(.system(size: 12, weight: .semibold)).foregroundStyle(InstantPrint.frameMuted)
                .padding(.top, 12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if session.recentPaths.isEmpty {
                        Text("Folders you open appear here.").font(.callout).foregroundStyle(InstantPrint.frameMuted)
                    }
                    ForEach(recents) { item in recentRow(item) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !session.hasStoppableCloudWork { ComputeFooterLine(session: session) }
            HStack {
                Button {
                    if let url = ProjectAccess.chooseFolder(prompt: "Open folder") { session.openProject(url: url) }
                } label: { Text("Open a folder…").underline() }
                    .buttonStyle(.plain).disabled(session.busy)
                Spacer()
                Menu {
                    Button("Compute") { session.workspace = .compute }
                    SettingsLink { Text("Accounts & settings") }
                    Button("Help") { openWindow(id: "help") }
                    Divider()
                    Button("Train from a Hugging Face dataset…") { showNewHub = true }.disabled(session.busy)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("More options")
                    .help("Compute, Accounts & settings, Help and training from Hugging Face")
            }.padding(.vertical, 6)
        }
        .padding(.horizontal, 18).padding(.bottom, 10)
        .frame(width: 290).frame(maxHeight: .infinity, alignment: .top)
        .background(InstantPrint.frame).foregroundStyle(InstantPrint.frameText)
        .environment(\.colorScheme, .dark)
    }

    private func door(
        _ title: String,
        kind: ProjectFolderKind,
        media: String,
        detail: String,
        action: @escaping () -> Void
    ) -> some View {
        let primary = kind == .production
        return Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let image = recents.first(where: { $0.kind == kind && $0.picture != nil })?.picture {
                        GeometryReader { size in
                            Image(nsImage: image).resizable().scaledToFill()
                                .frame(width: size.size.width, height: size.size.height, alignment: .top)
                        }
                    } else if let folder = Bundle.module.url(forResource: "Demo", withExtension: nil) {
                        PhotoView(url: folder.appendingPathComponent("images/\(media).jpg"), fill: true)
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 132).clipped()
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 16, weight: .bold))
                    Text(detail).font(.system(size: 13)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }.padding(.horizontal, 4).padding(.vertical, 12)
                Spacer(minLength: 0)
            }
            .padding(8).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .foregroundStyle(primary ? .white : InstantPrint.ink)
            .background(primary ? InstantPrint.developerButton : InstantPrint.paper)
            .shadow(color: .black.opacity(0.10), radius: 3, y: 1.5).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityElement(children: .combine)
    }

    private func recentRow(_ item: LauncherRecent) -> some View {
        Button {
            if let id = item.adapter { session.openAdapter(id) } else { session.openRecent(
                item.path,
                sceneID: item.scene
            ) }
        } label: {
            HStack(spacing: 10) {
                Group {
                    if let image = item.picture {
                        Image(nsImage: image).resizable().scaledToFill()
                    } else {
                        Rectangle().strokeBorder(InstantPrint.frameMuted, style: .init(lineWidth: 1, dash: [3]))
                    }
                }.frame(width: 34, height: 34).clipped()
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                    Text(item.detail).font(.system(size: 12)).foregroundStyle(InstantPrint.frameMuted).lineLimit(2)
                }
            }.padding(7).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(session.busy).help(item.path)
        .contextMenu {
            if item.scene != nil {
                Button("Open production") { session.openRecent(item.path) }
            }
            Button(item.scene == nil ? "Remove project from Recent" : "Remove scene from Recent") {
                if let scene = item.scene {
                    session.recents.forgetScene(scene, in: item.path)
                    Task { await loadRecents() }
                } else { session.forgetRecent(item.path) }
            }
        }
    }

    private func loadRecents() async {
        let items = await LauncherRecent.read(session, resolve: resolveRecent)
        if !Task.isCancelled { recents = items }
    }
}

enum StudioVersion {
    static let marketing: String = {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           Bundle.main.bundleIdentifier == "is.conceptstudio.app" { return version }
        guard let url = Bundle.module.url(forResource: "Version", withExtension: "txt"),
              let value = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
}
