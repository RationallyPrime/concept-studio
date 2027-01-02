import PrevisCore
import ShotsMedia
import SwiftUI

struct ShotTakesStep: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let takes: [TakeRecord]
    let finishes: [TakeRecord]
    @Binding var selected: UUID?
    let chosen: String?
    let placed: Bool
    let readOnly: Bool
    let live: H3CockpitLiveFeed
    let liveTakeID: UUID?
    let choosing: Bool
    let nextShot: () -> Void
    let choose: (TakeRecord) -> Void
    let review: (UUID) -> Void
    let repair: (UUID) -> Void
    let stop: (TakeRecord) -> Void
    @State private var styling: TakeRecord?
    @State private var newLook = ""
    @State private var showOriginal = false
    @State private var verdicts: [UUID: TakeVerdict] = [:]

    private var index: Int? {
        takes.firstIndex { $0.id == selected } ?? takes.firstIndex { $0.id == liveTakeID } ?? takes.indices.last
    }

    var body: some View {
        ShotStepColumns {
            ShotColumnHeading("Takes", help: ShotStepHelp.takes)
            if takes.isEmpty { Text("No takes yet").foregroundStyle(.secondary) }
            ForEach(takes.indices.reversed(), id: \.self) { row in
                takeRow(takes[row], number: row + 1)
            }
            if placed { Button("Next shot", action: nextShot) }
        } center: {
            if let index {
                let take = takes[index]
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text("Take \(index + 1)").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                        ShotInfo(ShotStepHelp.takePreview)
                    }
                    Text(label(for: take)).foregroundStyle(.secondary)
                }
                preview(take)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions(take) }.fixedSize()
                    VStack(alignment: .leading) { actions(take) }
                }
                .alert("Restyle the chosen take", isPresented: Binding(
                    get: { styling != nil }, set: { if !$0 { styling = nil } }
                ), presenting: styling) { source in
                    TextField("Describe the new look", text: $newLook)
                    Button("Create draft") { session.restyle(source, in: scene.id, style: newLook) }
                        .disabled(newLook.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("A new shot will follow the outlines of this take. Your edit stays intact. "
                        + "Review the cast and style references before you render.")
                }
            } else {
                Text("Choose Render to make a take of this shot.").foregroundStyle(.secondary)
            }
        } right: {
            let current = index.map { takes[$0] }
            TakeFinishControls(
                session: session, project: project, sceneID: scene.id, take: current,
                finishes: finishes, readOnly: readOnly
            )
            .id(current?.id)
            Divider()
            ShotColumnHeading("This take", help: ShotStepHelp.takeDetails)
            if let index {
                let take = takes[index]
                let size = take.recordedFrame
                VStack(spacing: 6) {
                    if let number = take.runNumber {
                        detail(
                            "Run",
                            [take.runName ?? "", "#\(number)"].filter { !$0.isEmpty }.joined(separator: " · ")
                        )
                    }
                    if take.isRefinement || take.recomposition != nil {
                        detail("Pass", take.displayRecipe)
                    } else {
                        detail("Speed", take.recordedSpeed)
                    }
                    detail("Frame", size.map { "\($0.width) × \($0.height)" } ?? "—")
                    detail("Seed", String(take.request.seed))
                }
                .font(.callout)
                if take.completedMovie != nil {
                    TakeVerdictPanel(
                        project: project, sceneID: scene.id, take: take, readOnly: readOnly, saved: loadVerdicts
                    ).id(take.id)
                }
                if take.runName == "" {
                    Text("A run name could not be generated for this take.").font(.callout).foregroundStyle(.secondary)
                }
                if take.request.promptRewriteFailed == true {
                    Text("The prompt rewrite did not happen. This take used your shot text.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let leftOut = take.request.promptLeftOut {
                    Text("The prompt writer did not get everything. " + leftOut.joined(separator: " "))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let warning = take.execution.warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(InstantPrint.attentionText)
                }
                deliveredFiles(take)
                if let prompt = take.submittedPrompt {
                    DisclosureGroup("Submitted prompts") {
                        Text(prompt).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.callout)
                    .id(take.id)
                }
            }
        }
        .task(id: takes.map(\.id)) { loadVerdicts() }
        .onChange(of: index.map { takes[$0].id }) { showOriginal = false }
        .onChange(of: index.map { takes[$0].id }, initial: true) { _, id in session.shown.take = id }
        .onChange(of: liveTakeID) { old, _ in
            // Keep this attempt in view when its live feed closes and its movie lands.
            if selected == nil, let old { selected = old }
        }
    }

    private func loadVerdicts() {
        verdicts = Dictionary(uniqueKeysWithValues: takes.compactMap { take in
            (try? project.verdict(sceneID: scene.id, take: take)).map { (take.id, $0) }
        })
    }

    private func detail(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func movieURL(_ output: TakeOutput?) -> URL? {
        output.flatMap { ReferenceAssetCatalog.safeRelativeURL($0.relativePath, base: project.directory) }
    }

    @ViewBuilder private func deliveredFiles(_ take: TakeRecord) -> some View {
        let finished = take.finishedMovie(in: finishes).map { [$0] } ?? []
        let files = (finished + take.outputs).compactMap(movieURL)
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Delivered files").font(.callout.weight(.semibold))
                ForEach(files, id: \.self) { url in
                    Button(url.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.link).lineLimit(1).truncationMode(.middle)
                        .help("Show in Finder")
                }
            }
            .font(.callout)
        }
    }

    private func isRendering(_ take: TakeRecord) -> Bool {
        take.execution.state == .running || (take.execution.state == .submitted
            && take.id == liveTakeID && (live.progress != nil || live.hasPreview))
    }

    private func label(for take: TakeRecord) -> String {
        if isRendering(take) { return "Rendering" }
        if take.execution.wasStopped { return "Stopped" }
        switch take.execution.state {
        case .waiting, .submitted: return "Queued"
        case .collecting: return "Downloading"
        case .retained: return "Waiting for download"
        default: return take.execution.state.label
        }
    }

    private func takeRow(_ take: TakeRecord, number: Int) -> some View {
        let current = index.map { takes[$0].id == take.id } == true
        let rendering = isRendering(take)
        let fraction = liveTakeID == take.id ? live.fraction : nil
        return Button { selected = take.id } label: {
            HStack(spacing: 8) {
                thumbnail(take)
                    .frame(width: 52, height: 40).background(.quaternary)
                    .clipShape(RoundedRectangle(cornerRadius: 4)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 3) {
                        Text("Take \(number)").font(.subheadline.bold())
                        Spacer(minLength: 0)
                        if rendering, let fraction {
                            Text(fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if rendering {
                        ProgressView(value: fraction).progressViewStyle(.linear)
                            .controlSize(.small).tint(InstantPrint.developerButton)
                            .accessibilityLabel("Rendering")
                    } else if take.id.uuidString == chosen {
                        Label("Chosen", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(InstantPrint.developerButton).font(.caption)
                    } else if let verdict = verdicts[take.id] {
                        Label(
                            verdict.decision == .approved ? "Approved" : "Rejected",
                            systemImage: verdict.decision == .approved ? "hand.thumbsup" : "hand.thumbsdown"
                        ).font(.caption).foregroundStyle(.secondary).help(verdict.reason)
                    }
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? Color.secondary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private func thumbnail(_ take: TakeRecord) -> some View {
        if let url = movieURL(take.finishedMovie(in: finishes) ?? take.playableOutput) {
            PhotoView(url: url, fill: true)
        } else if take.id == liveTakeID, let still = live.preview {
            Image(nsImage: still).resizable().scaledToFill()
        } else if take.id == liveTakeID, let url = live.previewVideo {
            PhotoView(url: url, fill: true)
        } else if take.id == liveTakeID, let animation = live.previewAnimation {
            H3CockpitLivePreview(feed: live).id(animation.id)
        } else {
            Image(systemName: "film").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func preview(_ take: TakeRecord) -> some View {
        let finished = take.finishedMovie(in: finishes)
        let output = (showOriginal ? nil : finished) ?? take.playableOutput
        let liveFeed = take.id == liveTakeID ? live : nil
        ShotTakePlayer(
            movie: movieURL(output), media: output?.media,
            live: liveFeed, requestedSeconds: take.request.requestedSeconds ??
                Double(take.request.expectedFrameCount) / Double(max(take.request.fps, 1))
        )
        if finished != nil {
            Picker("Playback", selection: $showOriginal) {
                Text("Finished").tag(false)
                Text("Original").tag(true)
            }.pickerStyle(.segmented).fixedSize().labelsHidden()
        }
    }

    @ViewBuilder private func actions(_ take: TakeRecord) -> some View {
        if [.waiting, .submitted, .running].contains(take.execution.state) {
            Button("Stop") { stop(take) }.disabled(readOnly)
        }
        if take.completedMovie != nil {
            Button(chosen == take.id.uuidString ? (placed ? "Open in scene" : "Add to scene") : "Choose") {
                choose(take)
            }.disabled(choosing || readOnly)
            Button("Repair") { repair(take.id) }.disabled(readOnly)
                .help("Repair a span of this take.")
        } else if take.repair != nil, take.execution.state == .failed {
            Button("Retry repair…") { review(take.id) }.disabled(readOnly)
        }
        if take.canReuseSettings {
            if chosen == take.id.uuidString, take.completedMovie != nil, take.request.renderModel != .ltx25 {
                Button("Restyle…") { newLook = ""; styling = take }.disabled(choosing || readOnly)
            }
            Button("Use these settings") { session.useSettings(of: take, in: scene.id) }.disabled(readOnly)
                .help("Open a new shot set up like this take. Nothing is rendered until you ask.")
        }
        if let playable = take.completedMovie == nil ? takes.last(where: { $0.completedMovie != nil }) : take {
            Button("Compare in Take review") { review(playable.id) }
        }
    }
}

private extension TakeRecord {
    var recordedSpeed: String {
        if let preset = request.controls["49.preset"]?.stringValue { return preset }
        if repair?.operation == .dialogue { return "Audio only" }
        if repair != nil, let steps = request.controls["30.steps"]?.intValue { return "\(steps) steps" }
        return "—"
    }

    var recordedFrame: ShotCanvas? {
        if let media = playableOutput?.media ?? repair?.sourceMedia {
            return ShotCanvas(width: media.width, height: media.height)
        }
        return isRefinement ? nil : ShotFrame.resolution(for: request)
    }
}
