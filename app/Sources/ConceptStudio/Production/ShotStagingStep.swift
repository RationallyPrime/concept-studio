import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct ShotStagingStep: View {
    let session: StudioSession
    let project: ProductionProject
    let edit: SceneEdit
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    @Binding var plan: ShotPlan
    /// For a larger step. It throws what setting `plan` only shows, so the whole step is dropped.
    let savePlan: (ShotPlan) throws -> Void
    let advanced: Bool
    let editBlocking: () -> Void
    @State private var selected = ShotFrameEndpoint.first
    @State private var directing = false

    private var hasBlocking: Bool {
        shot.hasBlocking(in: scene)
    }

    private var source: ShotFrameSource {
        plan.source(for: selected)
    }

    private var previous: PreviousShotFrame {
        PreviousShotFrame(scene: scene, shotID: shot.id, edit: edit)
    }

    var body: some View {
        ShotStepColumns(minimumSideWidth: 157, sideFraction: 1 / 6) {
            ShotColumnHeading(selected.rawValue)
            sources.disabled(store.isReadOnly)
        } center: {
            ShotColumnHeading("Staging", help: ShotStepHelp.frameWells)
            HStack(alignment: .top, spacing: 12) {
                ForEach(ShotFrameEndpoint.allCases, id: \.self) { endpoint in
                    frameWell(endpoint)
                }
            }
            let guide = followBlocking.wrappedValue && !plan.usesSolar ? (plan.blockingGuide ?? .pose) : nil
            ShotBlockingStrip(store: store, scene: scene, shot: shot, guide: guide)
                .id(guide)
                .padding(.top, 8)
            Button("Direct a reveal…") { directing = true }
                .disabled(shot.model != .h3 || plan.restyle != nil)
                .help(shot.model == .h3 ? "Compare four entrance timings in Blockout." : ShotReveal.needsH3)
                .sheet(isPresented: $directing) {
                    ShotRevealSheet(
                        session: session, project: project, store: store, scene: scene, shot: shot, edit: edit,
                        plan: plan, endpoint: { try await session.promptEndpoint(for: .directReveal, film: project) }
                    )
                }
        } right: {
            ShotColumnHeading("Blocking", help: ShotStepHelp.blocking)
            if plan.restyle != nil {
                Text("Restyle follows the outlines in the chosen take for its full length.")
                Button("Remove edge guide") { plan.restyle = nil }.disabled(store.isReadOnly)
            }
            let followLabel = "Follow the blocking"
            HStack(spacing: 6) {
                Toggle(followLabel, isOn: followBlocking)
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(InstantPrint.developer)
                Text(followLabel).fixedSize(horizontal: false, vertical: true)
                    .onTapGesture { followBlocking.wrappedValue.toggle() }
                    .accessibilityHidden(true)
            }.disabled(plan.restyle != nil || shot.model == .ltx25 || !hasBlocking || store.isReadOnly)
            if followBlocking.wrappedValue {
                Picker("Guide", selection: Binding(
                    get: { plan.usesSolar ? nil : (plan.blockingGuide ?? .pose) },
                    set: { (choice: BlockingGuide?) in
                        var updated = plan
                        updated.fullScene = choice == nil ? true : nil
                        if let choice { updated.blockingGuide = choice }
                        plan = updated
                    }
                )) {
                    Text("Pose").tag(BlockingGuide.pose)
                    Text("Layout boxes").tag(BlockingGuide.layout)
                    Text("Full scene").tag(nil as BlockingGuide?)
                }
                .disabled(store.isReadOnly)
                Text(plan.usesSolar
                    ? "Follow the set and camera. Keep a first frame to set the look. Add sound in Take review."
                    : plan.blockingGuide == .layout
                    ? "Boxes guide where each actor is in frame."
                    : "Pose guides how each actor moves.")
                    .font(.callout).foregroundStyle(.secondary)
                if plan.usesSolar, !SolarMode.supports(shot.canvas, frames: 22),
                   let size = SolarMode.closest(to: shot.canvas) {
                    Button("Use \(size.width) × \(size.height) for Full scene") {
                        do {
                            var updated = plan
                            try updated.setFrame(for: shot, exactly: size, in: store, persist: savePlan)
                        } catch { session.show(error) }
                    }.disabled(store.isReadOnly)
                }
            }
            if shot.model == .ltx25 {
                Text(
                    "Following blocking requires H3. LTX-2.5 can use Blockout frames as keys."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            Button(action: editBlocking) { Text("Open Blockout").frame(maxWidth: .infinity) }
            if advanced {
                ShotColumnHeading("Blocking settings", help: ShotStepHelp.blockingSettings)
                ShotAdvancedControls(section: .blocking, plan: $plan).disabled(store.isReadOnly || shot.model == .ltx25)
            }
        }
    }

    private var followBlocking: Binding<Bool> {
        Binding(get: { shot.model == .h3 && hasBlocking && plan.branches.contains(.controlVideo) }, set: { on in
            guard !store.isReadOnly, hasBlocking else { return }
            if on { plan.branches.insert(.controlVideo) } else { plan.branches.remove(.controlVideo) }
        })
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Text("Source").font(.subheadline.weight(.semibold))
                ShotInfo(ShotStepHelp.frameSource)
            }
            if hasBlocking || source == .blockout {
                StagingRadio(title: "Blockout", checked: source == .blockout) {
                    plan.setSource(.blockout, for: selected)
                }.disabled(!hasBlocking)
            }
            StagingRadio(title: "A picture", checked: isPicture) { if !isPicture { choosePicture(for: selected) } }
            if selected == .first {
                StagingRadio(
                    title: "Last frame of the previous shot",
                    checked: source == .previousShot,
                    help: previous.unavailableReason
                ) {
                    guard previous.unavailableReason == nil else { return }
                    plan.setSource(.previousShot, for: selected)
                }
                .disabled(previous.unavailableReason != nil)
            }
            StagingRadio(title: "None", checked: source == .none) { plan.setSource(.none, for: selected) }
            pictureAction(selected, from: selected)
            if selected == .last, plan.source(for: .first) != .none {
                pictureAction(.last, from: .first)
            }
            if store.stagingChanged(since: project.frameStaging(source), shotID: shot.id) {
                Label(Self.stagingMoved, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(InstantPrint.attentionText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isPicture {
                Button { choosePicture(for: selected) } label: {
                    Text("Replace picture…").frame(maxWidth: .infinity)
                }.padding(.top, 6)
            }
        }
    }

    private static let stagingMoved = "The staging has changed since this picture was made."

    private func pictureAction(_ endpoint: ShotFrameEndpoint, from base: ShotFrameEndpoint) -> some View {
        PictureAction(
            session: session,
            purpose: endpoint == .first ? .first : .last,
            destination: endpoint.rawValue.lowercased(),
            title: base == endpoint ? "Make or edit with AI…" : "Edit first frame…",
            aspect: shot.canvas.aspect,
            base: {
                let source = plan.source(for: base)
                var picture: PictureSource
                if source == .blockout {
                    let staging = store.staging(of: shot.id, last: base == .last)
                    let image = try await store.pictureGuide(
                        shot: shot,
                        directory: project.directory,
                        last: base == .last
                    )
                    picture = try PictureSource(png: MediaEditor.png(image), name: "Blockout")
                    picture.staging = staging
                } else if let current = try await project.externalFrame(source, scene: scene, shot: shot) {
                    picture = try PictureSource(png: MediaEditor.png(current.image), name: base.rawValue)
                    picture.staging = project.frameStaging(source)
                } else { return nil }
                return picture
            }, caution: { result in
                store.stagingChanged(since: result.receipt.staging, shotID: shot.id) ? Self.stagingMoved : nil
            }, keep: { result in
                guard !store.isReadOnly, session.production?.id == project.id else {
                    throw StudioError.message("Reopen this shot to set its frame.")
                }
                let picture = try result.withFile { try project.importFramePicture($0, receipt: result.receipt) }
                plan.setSource(picture, for: endpoint)
            }
        )
    }

    private func markedURL(_ source: ShotFrameSource) -> URL? {
        guard case let .picture(path) = source else { return nil }
        return ReferenceAssetPaths.confinedURL(relativePath: path, in: project.directory)
    }

    private var isPicture: Bool {
        if case .picture = source { return true }
        return false
    }

    private func frameWell(_ endpoint: ShotFrameEndpoint) -> some View {
        let source = plan.source(for: endpoint)
        return VStack(alignment: .leading, spacing: 7) {
            Text(endpoint.rawValue).font(.subheadline.weight(.semibold))
            Button { selected = endpoint } label: {
                ShotKeyPreview(
                    project: project, store: store, scene: scene, shot: shot, endpoint: endpoint,
                    source: source, edit: edit
                )
                .aspectRatio(1.26, contentMode: .fit)
                .padding(3)
                .overlay {
                    if selected == endpoint {
                        RoundedRectangle(cornerRadius: 9).strokeBorder(InstantPrint.developer, lineWidth: 2)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pictureMark(markedURL(source))
            .accessibilityLabel(endpoint.rawValue)
            .accessibilityAddTraits(selected == endpoint ? .isSelected : [])
            .overlay {
                if source == .none {
                    Button {
                        selected = endpoint
                        choosePicture(for: endpoint)
                    } label: {
                        Image(systemName: "plus").font(.title3)
                            .frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .foregroundStyle(.secondary).buttonStyle(.plain)
                    .accessibilityLabel("Choose picture for \(endpoint.rawValue.lowercased())")
                    .disabled(store.isReadOnly)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choosePicture(for endpoint: ShotFrameEndpoint) {
        guard !store.isReadOnly, let url = ProjectAccess.chooseImages(multiple: false).first else { return }
        do {
            let picture = try project.importFramePicture(url)
            plan.setSource(picture, for: endpoint)
        } catch { session.show(error) }
    }
}

/// Individual native radio controls allow the unavailable choice to carry its own tooltip.
private struct StagingRadio: NSViewRepresentable {
    let title: String
    let checked: Bool
    var help: String?
    let action: () -> Void

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            radioButtonWithTitle: title,
            target: context.coordinator,
            action: #selector(Coordinator.press)
        )
        button.allowsMixedState = false
        button.cell?.wraps = true
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.radio = self
        button.toolTip = help
        button.setAccessibilityHelp(help)
        button.title = title
        button.state = checked ? .on : .off
        button.isEnabled = context.environment.isEnabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context _: Context) -> CGSize? {
        guard let width = proposal.width, let cell = nsView.cell else { return nil }
        return cell.cellSize(forBounds: CGRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    @MainActor final class Coordinator: NSObject {
        var radio: StagingRadio
        init(_ radio: StagingRadio) {
            self.radio = radio
        }

        @objc func press(_ sender: NSButton) {
            // The model decides the selection, including when the picture panel is cancelled.
            sender.state = radio.checked ? .on : .off
            radio.action()
        }
    }
}

private struct ShotKeyPreview: View {
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let endpoint: ShotFrameEndpoint
    let source: ShotFrameSource
    let edit: SceneEdit
    @State private var image: CGImage?
    @State private var failure: String?

    private struct Key: Equatable {
        let scene: PrevisScene
        let source: ShotFrameSource
        let edit: SceneEdit
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        shape.fill(.quaternary.opacity(0.5)).overlay {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if source == .none {
                shape.strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4, 3]))
            } else if let failure {
                Image(systemName: "exclamationmark.triangle").help(failure).accessibilityLabel(failure)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .clipShape(shape)
        .task(id: Key(scene: scene, source: source, edit: edit)) {
            image = nil
            failure = nil
            do {
                let key = if source == .blockout {
                    try await store.pictureGuide(shot: shot, directory: project.directory, last: endpoint == .last)
                } else {
                    try await project.externalFrame(source, scene: scene, shot: shot)?.image
                }
                try Task.checkCancellation()
                image = key
            } catch {
                if !Task.isCancelled { failure = StudioSession.describe(error) }
            }
        }
    }
}
