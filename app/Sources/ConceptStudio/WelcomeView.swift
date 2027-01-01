import SwiftUI

/// The opening screen. It leads with the work you left, then your other films, then adapters.
struct WelcomeView: View {
    @Bindable var session: StudioSession
    var practiceFilm = PracticeFilm.archive
    var resolveRecent: (Data) throws -> URL = { try ProjectBookmark.resolve($0).url }
    @State private var showNewHub = false
    /// Nothing is drawn until the first read ends, so a returning user never sees the first-time screen flash by.
    @State private var work: [RecentWork]?

    private static let columns = [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 20, alignment: .top)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 34) {
                HStack(alignment: .firstTextBaseline) {
                    Text("ConceptStudio").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(StudioStyle.supportingText)
                    Spacer()
                    if session.busy { ProgressView().controlSize(.small).accessibilityLabel(session.message) }
                    ScreenHelpButton(screen: .welcome)
                }
                if let work {
                    if let latest = work.first { resume(latest) } else { firstTime }
                    if !work.isEmpty { films(work.dropFirst().filter { $0.kind != .adapter }) }
                    adapters(work.dropFirst().filter { $0.kind == .adapter })
                }
            }
            .disabled(session.busy)
            .padding(.horizontal, 44).padding(.top, 40).padding(.bottom, 32)
            .frame(maxWidth: 1180, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(alignment: .top) {
            Color.clear.frame(height: 40).contentShape(Rectangle()).gesture(WindowDragGesture())
        }
        .instantPrintGround()
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $showNewHub) { NewHubProjectSheet(session: session) }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if session.hasStoppableCloudWork {
                ComputeWindowFooter(session: session, context: "Opening screen")
            } else { footer }
        }
        .task(id: session.recentPaths) {
            await RecentWork.read(session, resolve: resolveRecent) { work = $0 }
        }
    }

    // MARK: The work you left

    private func resume(_ item: RecentWork) -> some View {
        let picture = item.picture.map { Image(nsImage: $0) }
        return lead(picture: picture, open: { open(item, at: item.scene?.id) }, words: {
            title(item.name)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.scene.map { "Left at \($0.name)" } ?? item.detail)
                if let opened = item.opened {
                    Text("Opened \(opened.formatted(.relative(presentation: .named)))")
                        .foregroundStyle(StudioStyle.supportingText)
                }
            }.font(.system(size: 14))
            if !item.waiting.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Waiting on you").font(.system(size: 13, weight: .bold))
                    ForEach(item.waiting.prefix(3)) { decision in
                        link(decision.title) { open(item, at: decision.scene) }.multilineTextAlignment(.leading)
                    }
                    if item.waiting.count > 3 { link("\(item.waiting.count - 3) more") { open(item, at: nil) } }
                }.padding(.top, 4)
            }
            HStack(spacing: 16) {
                primary("Continue") { open(item, at: item.scene?.id) }
                if item.scene != nil { link("All scenes") { open(item, at: nil) } }
            }.padding(.top, 6)
        })
        .contextMenu { options(item) }
    }

    private var firstTime: some View {
        lead(picture: Self.rooftop, open: {
            if let practiceFilm { practise(practiceFilm) } else { newFilm() }
        }, words: {
            if let practiceFilm {
                title("Start with City Lights")
                Text("A short practice film with its footage already shot. Choose the framing that plays best, "
                    + "cut the scene and export it. It’s free and needs no account.")
                    .font(.system(size: 14)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    primary("Open City Lights…") { practise(practiceFilm) }
                    link("New film…") { newFilm() }
                }.padding(.top, 6)
            } else {
                title("Make your first film")
                Text("Plan the shots, rehearse the action, render a few takes and cut the scene. "
                    + "Studio shows the price before it renders anything.")
                    .font(.system(size: 14)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                primary("New film…") { newFilm() }.padding(.top, 6)
            }
        })
    }

    private static let rooftop: Image? = Bundle.module.url(forResource: "Demo", withExtension: nil)
        .flatMap { NSImage(contentsOf: $0.appendingPathComponent("images/rooftop.jpg")) }
        .map { Image(nsImage: $0) }

    private func lead(
        picture: Image?, open: @escaping () -> Void, @ViewBuilder words: () -> some View
    ) -> some View {
        HStack(alignment: .center, spacing: 32) {
            Button(action: open) { print(picture) }.buttonStyle(.plain).accessibilityHidden(true)
                .frame(minWidth: 420, maxWidth: 680).layoutPriority(1)
            VStack(alignment: .leading, spacing: 12, content: words)
                .frame(minWidth: 260, maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Films and adapters

    private func films(_ items: [RecentWork]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Films") {}
            grid(items) {
                Button { newFilm() } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        Color.clear.aspectRatio(16 / 9, contentMode: .fit).overlay {
                            Rectangle().strokeBorder(InstantPrint.inkSecondary, style: .init(lineWidth: 1, dash: [4]))
                            Image(systemName: "plus").font(.system(size: 20))
                        }
                        Text("New film…").font(.system(size: 14, weight: .semibold))
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("New film…")
            }
        }
    }

    private func adapters(_ items: [RecentWork]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Adapters") {
                link("Library") { session.workspace = .adapterLibrary }
                link("Train an adapter…") {
                    if let url = ProjectAccess.chooseNewProject() { session.createProject(at: url) }
                }
            }
            if items.isEmpty {
                Text("Teach the model one person, outfit, style or movement from your own photos or clips, "
                    + "then use it in any film.")
                    .font(.system(size: 13)).foregroundStyle(StudioStyle.supportingText)
                link("Try training with practice photos") { session.useDemo() }
                    .disabled(session.gpu.hasRunningPod || session.gpu.isBusy)
                    .help("The runs are simulated. Nothing is rented or charged.")
            } else { grid(items) {} }
        }
    }

    private func grid(_ items: [RecentWork], @ViewBuilder first: () -> some View) -> some View {
        LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 22) {
            first()
            ForEach(items) { item in
                Button { open(item, at: nil) } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        print(item.picture.map { Image(nsImage: $0) })
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                            Text(item.detail).font(.system(size: 12.5)).lineLimit(2)
                                .foregroundStyle(StudioStyle.supportingText)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityElement(children: .combine).help(item.path)
                .contextMenu { options(item) }
            }
        }
    }

    @ViewBuilder private func options(_ item: RecentWork) -> some View {
        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
        }
        Button("Remove from this screen") { session.forgetRecent(item.path) }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 22) {
            ComputeFooterLine(session: session)
            Spacer()
            plain("Open a folder…") {
                if let url = ProjectAccess.chooseFolder(prompt: "Open folder") { session.openProject(url: url) }
            }.disabled(session.busy)
            plain("Train from Hugging Face…") { showNewHub = true }.disabled(session.busy)
            SettingsLink { Text("Settings") }.buttonStyle(.plain)
        }
        .font(.system(size: 13)).padding(.horizontal, 44).frame(height: 44)
        .frame(maxWidth: 1180).frame(maxWidth: .infinity)
        .background(InstantPrint.frame).foregroundStyle(InstantPrint.frameText)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Actions

    private func open(_ item: RecentWork, at scene: String?) {
        if let id = item.adapter { session.openAdapter(id) } else { session.openRecent(item.path, sceneID: scene) }
    }

    private func newFilm() {
        if let url = ProjectAccess.chooseNewProject(name: "Untitled Film", kind: .production) {
            session.createProduction(at: url)
        }
    }

    private func practise(_ archive: URL) {
        if let url = ProjectAccess.chooseNewProject(name: PracticeFilm.name, kind: .production) {
            session.openPracticeFilm(from: archive, at: url)
        }
    }

    // MARK: Pieces

    private func print(_ picture: Image?) -> some View {
        Color.clear.aspectRatio(16 / 9, contentMode: .fit)
            .overlay(alignment: .top) {
                if let picture { picture.resizable().scaledToFill() } else {
                    Rectangle().fill(InstantPrint.chip)
                        .overlay { Image(systemName: "film").foregroundStyle(StudioStyle.supportingText) }
                }
            }
            .clipped().contentShape(Rectangle())
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 30, weight: .bold)).lineLimit(3).accessibilityAddTraits(.isHeader)
    }

    private func heading(_ text: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                Text(text).font(.system(size: 17, weight: .bold)).accessibilityAddTraits(.isHeader)
                Spacer()
                actions()
            }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
            .controlSize(.large).keyboardShortcut(.defaultAction)
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).underline().font(.system(size: 13, weight: .semibold)) }
            .buttonStyle(.plain).foregroundStyle(StudioStyle.accent)
    }

    private func plain(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain)
    }
}
