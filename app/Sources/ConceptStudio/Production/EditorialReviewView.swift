import AVKit
import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// Native ConceptStudio editorial review player.
/// Sticky video player on the left with timecoded notes, alternate takes, reversible auditions,
/// independent accept/revise/dismiss decisions, stale-cut diffing, and on-request assistant review on the right.
struct EditorialReviewSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let onClose: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var engine: EditorialReviewEngine?
    @State private var loadError: String?
    @State private var askingAssistant = false
    @State private var assistantFocus = ""
    @State private var showingAssistantPrompt = false
    @State private var directorNotePlacementID: UUID?
    @State private var repairRequest: RepairSheetContext?
    @State private var repairOperation = TakeRepair.Operation.region
    @State private var takeReviewTarget: TakeReviewTarget?

    private struct RepairSheetContext: Identifiable {
        let id = UUID()
        let noteID: UUID
        let repair: EditorialAlternative.ProposedRepair
        let parent: TakeRecord
        let attempts: [TakeRecord]
    }

    private struct TakeReviewTarget: Identifiable {
        let id = UUID()
        let shot: Shot
        let takes: [TakeRecord]
        let selectedTakeID: UUID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar
            Divider()
            contentBody
        }
        .frame(minWidth: 1020, minHeight: 680)
        .task { await openEngine() }
        .onDisappear { engine?.tearDown() }
        .sheet(
            isPresented: Binding(
                get: { directorNotePlacementID != nil },
                set: { if !$0 { directorNotePlacementID = nil } }
            ),
            onDismiss: {
                if let engine { Task { try? await engine.reloadFromDisk() } }
            },
            content: { directorNoteSheetContent }
        )
        .sheet(item: $repairRequest) { context in
            repairSheetContent(context)
        }
        .sheet(item: $takeReviewTarget) { target in
            TakeReview(
                session: session,
                project: project,
                scene: scene,
                shot: target.shot,
                takes: target.takes,
                selectedTakeID: target.selectedTakeID,
                readOnly: !project.isSceneWritable(scene.id),
                onClose: {
                    takeReviewTarget = nil
                    if let engine { Task { try? await engine.reloadFromDisk() } }
                },
                onChoose: { _ in
                    if let engine { Task { try? await engine.reloadFromDisk() } }
                }
            )
            .frame(minWidth: 980, minHeight: 640)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        if let engine {
            HStack(alignment: .top, spacing: 0) {
                playerColumn(engine)
                    .frame(minWidth: 380, idealWidth: 460, maxWidth: 500)
                    .background(InstantPrint.frame)
                    .foregroundStyle(InstantPrint.frameText)
                    .environment(\.colorScheme, .dark)
                Divider()
                notesColumn(engine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .instantPrintGround()
            }
        } else if let loadError {
            VStack(alignment: .leading, spacing: 10) {
                Text("Could not open editorial review").font(.headline)
                Text(loadError).foregroundStyle(InstantPrint.attentionText)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .instantPrintGround()
        } else {
            ProgressView("Loading saved cut…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .instantPrintGround()
        }
    }

    @ViewBuilder
    private var directorNoteSheetContent: some View {
        if let engine, let placementID = directorNotePlacementID {
            DirectorNoteSheet(
                session: session,
                project: project,
                scene: scene,
                edit: engine.edit,
                cut: engine.cut,
                placementID: placementID,
                endpoint: session.promptEndpoint
            )
        }
    }

    private func repairSheetContent(_ context: RepairSheetContext) -> some View {
        TakeRepairSheet(
            session: session,
            project: project,
            sceneID: scene.id,
            parent: context.parent,
            frames: context.repair.sourceRange,
            retry: nil,
            operation: $repairOperation,
            attempts: context.attempts,
            queued: { _ in
                if let engine { try? engine.reopen(noteID: context.noteID) }
            },
            openCompute: {
                repairRequest = nil
                dismiss()
                onClose()
                session.workspace = .compute
            },
            checkSource: {
                guard let engine else { return }
                let current = try project.edit(for: scene.id)
                _ = try project.resolveCutSyncCheck(
                    edit: current,
                    expectedPlacement: context.repair.placementID,
                    expectedTake: context.repair.takeID
                )
                if engine.drift.isStale {
                    throw StudioError.message("The cut changed since review. Acknowledge the cut changes first.")
                }
            },
            change: context.repair.change,
            region: context.repair.region
        )
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(scene.name) · Editorial review").font(.title3.bold())
                if let engine {
                    let duration = EditorialReviewRevision.timecode(frame: engine.totalCutFrames)
                    let rev = String(engine.revision.prefix(8))
                    Text("\(engine.cutRows.count) placements · \(duration) · rev \(rev)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let engine {
                Button("Refresh cut") {
                    Task {
                        do { try await engine.reloadFromDisk() } catch {
                            loadError = StudioSession.describe(error)
                        }
                    }
                }
                .disabled(askingAssistant)

                Button("Ask assistant to review cut…") {
                    showingAssistantPrompt.toggle()
                }
                .disabled(askingAssistant || engine.cutRows.isEmpty)
            }
            Button("Done") {
                engine?.tearDown()
                dismiss()
                onClose()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(askingAssistant)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(InstantPrint.paper)
        .environment(\.colorScheme, .light)
    }
}

private extension EditorialReviewSheet {
    func playerColumn(_ engine: EditorialReviewEngine) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            playerViewport(engine)
            playerTimeReadout(engine)
            playerTransport(engine)
            Divider().background(InstantPrint.frameRule)
            savedCutOrderList(engine)
            if let notice = engine.lastNotice {
                Text(notice).font(.caption).foregroundStyle(InstantPrint.idleDot)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
    }
}

extension EditorialReviewSheet {
    func playerViewport(_ engine: EditorialReviewEngine) -> some View {
        ZStack(alignment: .topLeading) {
            Color.black
            // No native controls: play, scrub and step go through the engine, which holds the review window.
            TakeReviewPicture(player: engine.player)
            if let crop = engine.activeCropAudition {
                Label("Audition · \(crop.crop.summary) (unsaved)", systemImage: "crop")
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(InstantPrint.developer, in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(.white)
                    .padding(10)
            } else if let audio = engine.activeAudioAudition {
                Label("Audition sound · \(audio.label) (unsaved)", systemImage: "waveform")
                    .font(.caption.bold())
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(InstantPrint.demo, in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(InstantPrint.demoText)
                    .padding(10)
            } else if let trim = engine.activeTrimAudition {
                Label(
                    "Audition trim · \(trim.inFrame)–\(trim.outFrameExclusive - 1) (unsaved)",
                    systemImage: "scissors"
                )
                .font(.caption.bold())
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(InstantPrint.developer, in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(.white)
                .padding(10)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

private extension EditorialReviewSheet {
    func playerTimeReadout(_ engine: EditorialReviewEngine) -> some View {
        let minFrame = Double(engine.activeWindow.lowerBound)
        let maxFrame = Double(max(engine.activeWindow.lowerBound + 1, engine.activeWindow.upperBound - 1))
        let startTC = EditorialReviewRevision.timecode(frame: engine.activeWindow.lowerBound)
        let endTC = EditorialReviewRevision.timecode(frame: engine.activeWindow.upperBound)
        return VStack(alignment: .leading, spacing: 6) {
            Text(engine.activeSourceLabel)
                .font(.callout.bold())
                .foregroundStyle(InstantPrint.frameText)
            HStack {
                Text(EditorialReviewRevision.timecode(frame: engine.currentFrame))
                    .font(.title3.bold().monospacedDigit())
                Spacer()
                let low = engine.activeWindow.lowerBound
                let high = engine.activeWindow.upperBound - 1
                Text("Window \(startTC)–\(endTC) (\(low)–\(high)f)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(InstantPrint.frameMuted)
            }
            Slider(
                value: Binding(
                    get: { min(max(Double(engine.currentFrame), minFrame), maxFrame) },
                    set: { engine.scrub(to: Int($0.rounded())) }
                ),
                in: minFrame ... maxFrame,
                step: 1
            )
            .accessibilityLabel("Review playhead")
        }
    }

    func playerTransport(_ engine: EditorialReviewEngine) -> some View {
        HStack(spacing: 8) {
            Button { engine.togglePlayPause() } label: {
                Image(systemName: engine.playing ? "pause.fill" : "play.fill")
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityLabel(engine.playing ? "Pause" : "Play")

            Button { engine.step(-1) } label: { Image(systemName: "backward.frame") }
                .accessibilityLabel("Previous frame")
            Button { engine.step(1) } label: { Image(systemName: "forward.frame") }
                .accessibilityLabel("Next frame")

            Button("Full cut") {
                Task { await engine.playFullCut(autoplay: true) }
            }
            .buttonStyle(InkSegmentStyle(selected: engine.activeMode == .fullCut))

            Button("Replay") { engine.replayActiveWindow() }

            Button(engine.halfSpeed ? "Normal speed" : "½ speed") {
                engine.toggleHalfSpeed()
            }
            .buttonStyle(InkSegmentStyle(selected: engine.halfSpeed))

            Button(engine.looping ? "Loop on" : "Loop off") {
                engine.toggleLooping()
            }
            .buttonStyle(InkSegmentStyle(selected: engine.looping))
        }
    }

    func savedCutOrderList(_ engine: EditorialReviewEngine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved cut order").font(.caption.bold()).foregroundStyle(InstantPrint.frameMuted)
            ForEach(Array(engine.cutRows.enumerated()), id: \.element.id) { index, row in
                HStack(spacing: 6) {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(InstantPrint.frameMuted)
                    Text(row.shotName).lineLimit(1)
                    Spacer()
                    Text("src \(row.inFrame)–\(row.outFrameExclusive - 1)")
                        .font(.caption.monospacedDigit()).foregroundStyle(InstantPrint.frameMuted)
                    Text("cut \(row.timelineStartFrame)–\(row.timelineEndFrameExclusive - 1)")
                        .font(.caption.monospacedDigit()).foregroundStyle(InstantPrint.frameItem)
                    if let crop = row.crop {
                        Text(crop.summary).font(.caption).foregroundStyle(InstantPrint.developer)
                    }
                }
                .font(.caption)
            }
        }
    }

    func notesColumn(_ engine: EditorialReviewEngine) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(engine.session.title).font(.title2.bold()).foregroundStyle(InstantPrint.ink)
                    Text(engine.session.summary).font(.callout).foregroundStyle(InstantPrint.inkSecondary)
                }
                if showingAssistantPrompt {
                    assistantRequestPanel(engine)
                }
                if engine.drift.isStale {
                    staleCutBanner(engine)
                }
                ForEach(engine.session.notes) { note in
                    EditorialReviewNoteCard(
                        session: session,
                        project: project,
                        scene: scene,
                        engine: engine,
                        note: note,
                        onOpenDirectorNote: { placementID in
                            engine.pause()
                            directorNotePlacementID = placementID
                        },
                        onOpenTakeReview: { shot, takes, selectedTakeID in
                            engine.pause()
                            takeReviewTarget = TakeReviewTarget(
                                shot: shot, takes: takes, selectedTakeID: selectedTakeID
                            )
                        },
                        onOpenRepair: { repair in
                            openRepairSheet(repair, noteID: note.id, engine: engine)
                        }
                    )
                }
            }
            .padding(20)
        }
    }

    func assistantRequestPanel(_ engine: EditorialReviewEngine) -> some View {
        PrintPanel {
            VStack(alignment: .leading, spacing: 8) {
                Text("Ask assistant to review the saved cut").font(.headline)
                Text(
                    "The shot prompt model receives opening frames, placement trims, prompts, and the list of " +
                        "unused takes. Provider charges may apply. Reviewing never starts a render or edits the cut."
                )
                .font(.caption)
                .foregroundStyle(InstantPrint.inkSecondary)
                TextField(
                    "Optional focus (e.g. check seams, pacing, or alternate expressions)",
                    text: $assistantFocus
                )
                .textFieldStyle(.roundedBorder)
                .disabled(askingAssistant)
                HStack {
                    if askingAssistant {
                        ProgressView("Reviewing saved cut…").controlSize(.small)
                    } else {
                        Button("Prepare review notes") { runAssistantReview(engine) }
                            .buttonStyle(.borderedProminent)
                        Button("Cancel") { showingAssistantPrompt = false }
                    }
                }
            }
        }
    }

    func staleCutBanner(_ engine: EditorialReviewEngine) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("The cut moved since this review was prepared", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(InstantPrint.attentionText)
            Text(
                "Review baseline \(String(engine.drift.baselineRevision.prefix(8))) → " +
                    "current cut \(String(engine.drift.currentRevision.prefix(8)))."
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(InstantPrint.inkSecondary)
            ForEach(Array(engine.drift.changes.enumerated()), id: \.offset) { _, change in
                Text("• \(change)").font(.callout).foregroundStyle(InstantPrint.ink)
            }
            Button("Acknowledge changes and re-anchor notes") {
                Task {
                    do { try await engine.acknowledgeCutChanges() } catch {
                        session.errorMessage = StudioSession.describe(error)
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(InstantPrint.attentionWash, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(InstantPrint.attention, lineWidth: 1)
        }
    }

    func openEngine() async {
        do {
            engine = try await EditorialReviewEngine.open(project: project, scene: scene)
        } catch {
            loadError = StudioSession.describe(error)
        }
    }

    func runAssistantReview(_ engine: EditorialReviewEngine) {
        askingAssistant = true
        Task { @MainActor in
            defer { askingAssistant = false }
            do {
                let endpoint = try await session.promptEndpoint()
                let updated = try await EditorialReviewAssistant.reviewCut(
                    project: project,
                    scene: scene,
                    edit: engine.edit,
                    cut: engine.cut,
                    focusNote: assistantFocus,
                    using: endpoint
                )
                try await engine.replaceSession(updated)
                showingAssistantPrompt = false
                assistantFocus = ""
            } catch {
                session.errorMessage = StudioSession.describe(error)
            }
        }
    }

    func openRepairSheet(
        _ repair: EditorialAlternative.ProposedRepair,
        noteID: UUID,
        engine: EditorialReviewEngine
    ) {
        engine.pause()
        do {
            let parent = try project.take(sceneID: scene.id, shotID: repair.shotID, id: repair.takeID)
            let attempts = try project.readableTakes(sceneID: scene.id, shotID: repair.shotID).takes
            repairOperation = repair.operation
            repairRequest = RepairSheetContext(noteID: noteID, repair: repair, parent: parent, attempts: attempts)
        } catch {
            session.errorMessage = StudioSession.describe(error)
        }
    }
}

private extension ProductionProject {
    func resolveCutSyncCheck(
        edit: SceneEdit,
        expectedPlacement: UUID,
        expectedTake: UUID
    ) throws -> SceneEdit.Placement {
        guard let placement = edit.placements.first(where: { $0.placementID == expectedPlacement }),
              edit.chosenTakeByShot[placement.shotID] == expectedTake.uuidString else {
            throw StudioError.message("The cut or chosen take changed. Reopen the review note before repairing.")
        }
        return placement
    }
}
