import AVKit
import PrevisCore
import ShotsMedia
import SwiftUI

struct ProductionEditView: View {
    let session: StudioSession

    var body: some View {
        if let project = session.production, let scene = session.sceneShots?.currentScene {
            SceneEditView(session: session, project: project, scene: scene)
                .id(scene.id)
        }
    }
}

private struct SceneEditView: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    @State private var edit: SceneEdit?
    @State private var finishes: [TakeRecord] = []
    @State private var cut: SceneCut?
    @State private var player = AVPlayer()
    @State private var time = CMTime.zero
    @State private var playing = false
    @State private var takeNumbers: [UUID: Int] = [:]
    @State private var boards: [UUID: SceneBoard] = [:]
    @State private var boardPlayback = SceneBoardPlayback()
    @State private var shotTakes: [ShotID: Int] = [:]
    @State private var showingPlacement = false
    @State private var showingNote = false
    @State private var showingReview = false
    @State private var selection: UUID?
    @State private var revision = 0
    @State private var canvas: ShotCanvas?
    @State private var mode = SceneExportMode.movie
    @State private var chosenCodec: SceneCodec?
    @State private var showingExport = false
    @State private var exportCut: SceneCut?
    @State private var lastExport: URL?
    /// In a short window the settings scroll beside the viewer, so the strip of shots stays in view.
    @State private var short = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 24) {
                    SceneCutViewer(
                        cut: cut, player: player, takeNumbers: takeNumbers, boards: boards,
                        playback: boardPlayback, time: $time, playing: $playing
                    )
                    if short {
                        // The overlay takes the viewer's height instead of adding its own.
                        Color.clear.frame(width: 240).frame(maxHeight: .infinity).overlay {
                            ScrollView { exportSettings.padding(.trailing, 12) }.scrollIndicatorsFlash(onAppear: true)
                        }
                    } else {
                        exportSettings.frame(idealWidth: 236, maxWidth: 240)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(InstantPrint.frameText)
                .padding(.horizontal, 24).padding(.vertical, 18).background(InstantPrint.frame)
                .environment(\.colorScheme, .dark)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(scene.name).font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                            if !short {
                                Text("Put the chosen takes in order, trim them, and export the finished scene.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let change = history.done.last {
                            Button("Undo \(change.name)") { history.undo() }.disabled(edit == nil)
                        }
                        if let change = history.undone.last {
                            Button("Redo \(change.name)") { history.redo() }.disabled(edit == nil)
                        }
                        SceneSplitButton(cut: cut, time: time, playing: playing) { item, frame in
                            save("split") { selection = try $0.split(item, at: frame) }
                        }
                        Button("Open shot") {
                            if let item = cut?.placements.first(where: { $0.id == selection }) {
                                player.pause()
                                session.openShot(of: item, at: time, in: scene, edit: edit)
                            }
                        }.disabled(selection == nil || cut == nil || edit == nil)
                        Button("Director’s note…") { player.pause(); showingNote = true }
                            .disabled(selection == nil || cut == nil || edit == nil)
                        Button("Review cut…") { player.pause(); showingReview = true }
                            .disabled(cut?.placements.isEmpty != false || edit == nil)
                        Menu("Add shot") {
                            ForEach(scene.shots) { shot in
                                Button(shot.name) { add(shot.id) }
                            }
                        }.fixedSize().disabled(edit == nil || scene.shots.isEmpty)
                    }
                    if let cut, !cut.placements.isEmpty {
                        strip(cut)
                        if let selected = cut.placements.first(where: { $0.id == selection }) {
                            DisclosureGroup(
                                "Trim and placement options · " + selected.name,
                                isExpanded: $showingPlacement
                            ) {
                                placementControls(selected, in: cut)
                            }
                        }
                    } else if cut != nil {
                        Text("Add a shot to start the cut.").foregroundStyle(.secondary)
                    }
                    if let lastExport {
                        DeliveredFileActions(url: lastExport)
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < 700 } action: { short = $0 }
        .instantPrintGround()
        .task(id: revision) { await reload() }
        .modifier(SceneBoards(
            project: project, scene: scene, edit: edit, cut: cut, store: session.sceneShots, time: time,
            playback: boardPlayback, boards: $boards
        ))
        .onChange(of: session.compute.jobs.records.filter {
            if case let .productionFinish(sceneID, _) = $0.request { return sceneID == scene.id }
            return false
        }) { refresh() }
        .onChange(of: history.steps) { refresh() }
        .onChange(of: session.outsideEdits) { if !showingNote, !showingReview, history.follow(edit) { refresh() } }
        .onDisappear { player.pause() }
        .onChange(of: selection) { _, id in
            session.screenplay.shotInEdit = edit?.placements.first { $0.placementID == id }?.shotID
        }
        .sheet(isPresented: $showingNote, onDismiss: refresh) {
            if let edit, let cut, let selection {
                DirectorNoteSheet(
                    session: session, project: project, scene: scene, edit: edit, cut: cut,
                    placementID: selection, endpoint: session.promptEndpoint
                )
            }
        }
        .sheet(isPresented: $showingReview, onDismiss: refresh) {
            EditorialReviewSheet(session: session, project: project, scene: scene) { showingReview = false }
        }
        .sheet(isPresented: $showingExport) {
            if let cut = exportCut {
                SceneExportSheet(
                    session: session, cut: cut, mode: mode, codec: codec,
                    project: project, scene: scene, edit: edit, target: loudness
                ) {
                    lastExport = $0
                }
            }
        }
        .preference(
            key: SceneDurationLabel.self,
            value: cut.flatMap { SceneRowSummary.durationLabel(seconds: $0.duration.seconds) }
        )
        .preference(key: ShotPrimaryAction.self, value: .init(
            title: "Export scene", context: scene.name, detail: cutDetail, disabled: cut?.placements.isEmpty != false
        ) {
            player.pause()
            exportCut = cut
            showingExport = true
        })
    }

    /// One movie is for watching. Clips and an edit list go to another editor, which wants every detail.
    private var codec: SceneCodec {
        chosenCodec ?? (mode == .movie ? .h264 : .proRes)
    }

    private var history: SceneEditHistory {
        session.editHistory(for: scene.id)
    }

    private var exportSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Finishing").font(.headline)
            Text("Choose one GPU finish for the trimmed shots. Queue it from each shot’s placement options.")
                .font(.caption).foregroundStyle(InstantPrint.frameMuted)
            ForEach(SceneFinish.Settings.allCases, id: \.self) { setting in
                Divider()
                Toggle(isOn: Binding(get: { edit?.sceneFinish == setting }, set: { enabled in
                    save("finishing") { $0.sceneFinish = enabled ? setting : nil }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(setting == .upscale ? "Upscale 2×" : "Smooth motion to 48 fps").bold()
                        Text(finishNote(setting)).foregroundStyle(InstantPrint.frameMuted).font(.caption)
                    }
                }.toggleStyle(.checkbox).disabled(edit == nil)
            }
            Divider()
            Toggle(isOn: Binding(get: { loudness.wrappedValue == .minus16 }, set: {
                loudness.wrappedValue = $0 ? .minus16 : .noChange
            })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Loudness to −16 LUFS").bold()
                    Text("On the Mac, free").font(.caption).foregroundStyle(InstantPrint.frameMuted)
                }
            }.toggleStyle(.checkbox).disabled(edit == nil)
            Text("Export").font(.headline)
            Picker("Export as", selection: $mode) {
                Text("One movie").tag(SceneExportMode.movie)
                Text("Each shot as its own finished clip").tag(SceneExportMode.clips)
                Text("Edit list for Final Cut or Resolve").tag(SceneExportMode.fcpxml)
            }.pickerStyle(.radioGroup).labelsHidden()
            DisclosureGroup("Output settings") {
                // The edit list ships movie copies of the sources; the codec is theirs.
                Picker("Codec", selection: Binding(get: { codec }, set: { chosenCodec = $0 })) {
                    ForEach(SceneCodec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Canvas", selection: $canvas) {
                    Text("Automatic").tag(nil as ShotCanvas?)
                    ForEach(ShotCanvas.presets, id: \.self) { preset in
                        Text("\(preset.width) × \(preset.height)").tag(Optional(preset))
                    }
                }.onChange(of: canvas) { refresh() }
                if let cut {
                    let fps = Int((1 / cut.frameDuration.seconds).rounded())
                    Text("\(Int(cut.size.width)) × \(Int(cut.size.height)) · \(fps) fps")
                        .font(.caption).foregroundStyle(InstantPrint.frameMuted).monospacedDigit()
                }
            }
            SceneStoryboardButton(session: session, project: project, scene: scene, edit: edit, cut: cut) {
                lastExport = $0
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func strip(_ cut: SceneCut) -> some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - 6, CGFloat(cut.placements.count) * 98)
            ScrollView(.horizontal) {
                VStack(spacing: 6) {
                    SceneTimeRuler(cut: cut, time: time, width: width)
                    HStack(spacing: 0) {
                        ForEach(Array(cut.placements.enumerated()), id: \.element.id) { index, item in
                            placementCard(item, in: cut, index: index, stripWidth: width)
                        }
                    }
                }.padding(3)
            }
        }.frame(height: 190).accessibilityLabel("Placements in edit order")
    }

    private func placementCard(
        _ item: SceneCut.Placement,
        in cut: SceneCut,
        index: Int,
        stripWidth: CGFloat
    ) -> some View {
        let placement = edit?.placements.first { $0.placementID == item.id }
        let shot = scene.shots.first { $0.id == placement?.shotID }
        let current = time >= item.offset && time < item.offset + item.duration
        let width = SceneTimeRuler.width(of: item, in: cut, strip: stripWidth)
        return Button {
            selection = item.id
            player.pause()
            player.seek(to: item.offset, toleranceBefore: .zero, toleranceAfter: .zero)
        } label: {
            ScenePlacementCard(
                item: item,
                ordinal: index + 1,
                selected: playing ? current : item.id == selection,
                width: width - 6,
                planned: shot?.prompt != nil,
                playing: playing && current,
                takeCount: shot.flatMap { shotTakes[$0.id] },
                board: boards[item.id]
            )
        }.buttonStyle(.plain).frame(width: width)
            .draggable(item.id.uuidString)
            .dropDestination(for: String.self) { strings, _ in
                guard let value = strings.first, let id = UUID(uuidString: value),
                      let edit, edit.placements.contains(where: { $0.placementID == id }) else { return false }
                move(id, to: index)
                return true
            }
    }

    private func placementControls(_ item: SceneCut.Placement, in cut: SceneCut) -> some View {
        let index = cut.placements.firstIndex { $0.id == item.id } ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(item.name).font(.headline)
                Spacer()
                Button("Move earlier", systemImage: "arrow.left") { move(item.id, to: index - 1) }
                    .disabled(index == 0)
                Button("Move later", systemImage: "arrow.right") { move(item.id, to: index + 1) }
                    .disabled(index + 1 == cut.placements.count)
                Button("Repeat") { repeatPlacement(item.id) }
                Button("Remove") { save("removal") { $0.placements.removeAll { $0.placementID == item.id } } }
            }
            if let issue = item.issue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .foregroundStyle(InstantPrint.attentionText).font(.callout)
            }
            if let edit, let placement = edit.placements.first(where: { $0.placementID == item.id }) {
                SceneFinishControls(
                    session: session,
                    project: project,
                    scene: scene,
                    edit: edit,
                    item: item,
                    placement: placement,
                    finishes: finishes
                ) { settings in
                    save("finishing") { updated in
                        guard let index = updated.placements.firstIndex(where: { $0.placementID == item.id })
                        else { return }
                        updated.placements[index].finishOverride = settings
                    }
                }
            }
            if let edit, let first = cut.joined(before: item.id, in: edit) {
                SceneJoinControl(cut: cut, first: first, second: item) { frame in
                    save("cut") { try $0.moveCut(between: first, and: item, to: frame, in: cut) }
                }.id(item.id)
            }
            if item.url != nil {
                SceneTrimControls(placement: item) { first, last in
                    save("trim") { try $0.trim(item.id, first: first, last: last, frameCount: item.frameCount) }
                }.id(item.id)
            } else if let original = edit?.placements.first(where: { $0.placementID == item.id }),
                      original.inFrame != nil || original.outFrameExclusive != nil {
                Button("Reset trim to full length") {
                    save("trim") {
                        try $0.trim(item.id, first: 0, last: item.frameCount - 1, frameCount: item.frameCount)
                    }
                }
            }
        }
    }

    private func add(_ shot: ShotID) {
        save("added shot") { selection = project.place(shot, in: scene, edit: &$0) }
    }

    private func repeatPlacement(_ id: UUID) {
        save("repeat") { selection = $0.repeatPlacement(id) }
    }

    private func move(_ id: UUID, to index: Int) {
        save("move") { $0.move(id, to: index) }
    }

    private var loudness: Binding<LoudnessTarget> {
        Binding(get: { edit?.loudness ?? .noChange }, set: { value in
            save("loudness", reloadCut: false) { $0.loudness = value == .noChange ? nil : value }
        })
    }

    private func save(_ name: String, reloadCut: Bool = true, _ mutate: (inout SceneEdit) throws -> Void) {
        guard let edit else { return }
        do {
            var updated = edit
            try mutate(&updated)
            try project.saveEdit(updated, replacing: edit, for: scene.id)
            history.record(name, from: edit, to: updated)
            if !reloadCut {
                self.edit = updated
                return
            }
        } catch { session.errorMessage = StudioSession.describe(error) }
        refresh()
    }

    private func refresh() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        cut = nil
        edit = nil
        revision += 1
    }

    private func reload() async {
        do {
            let edit = try project.edit(for: scene.id)
            history.reconcile(with: edit)
            let records = try session.compute.store.failure == nil
                ? session.compute.jobs.sceneFinishes(in: project, sceneID: scene.id) : project
                .finishes(sceneID: scene.id)
            var resolved = try await project.resolveCut(scene: scene, edit: edit, finishRecords: records)
            try Task.checkCancellation()
            if let canvas {
                resolved = resolved.withCanvas(CGSize(width: canvas.width, height: canvas.height))
            }
            cut = resolved
            self.edit = edit
            finishes = records
            var numbers: [UUID: Int] = [:]
            var counts: [ShotID: Int] = [:]
            for (shotID, placements) in Dictionary(grouping: edit.placements, by: \.shotID) {
                guard let takes = try? project.readableTakes(sceneID: scene.id, shotID: shotID).takes else { continue }
                counts[shotID] = takes.count
                if let ordinal = takes.firstIndex(where: { $0.id.uuidString == edit.chosenTakeByShot[shotID] }) {
                    for placement in placements {
                        numbers[placement.placementID] = ordinal + 1
                    }
                }
            }
            takeNumbers = numbers
            shotTakes = counts
            let routed = edit.placements.first { $0.shotID == session.sceneShots?.currentShotID }?.placementID
            if let asked = session.screenplay.takePlacement() { selection = asked }
            let selected = resolved.placements.first { $0.id == selection } ??
                resolved.placements.first { $0.id == routed } ?? resolved.placements.first
            selection = selected?.id
            guard selected != nil else { return }
            let item = try await SceneMovie.playerItem(resolved)
            try Task.checkCancellation()
            player.replaceCurrentItem(with: item)
            if let current = resolved.placements.first(where: { $0.id == selection }) {
                _ = await player.seek(to: current.offset, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } catch {
            if !Task.isCancelled { session.errorMessage = StudioSession.describe(error) }
        }
    }
}

private extension SceneEditView {
    var cutDetail: String? {
        guard let cut else { return nil }
        let count = cut.placements.count
        let missing = cut.placements.count { $0.url == nil }
        return "\(count) \(count == 1 ? "shot" : "shots") · " +
            (SceneRowSummary.durationLabel(seconds: cut.duration.seconds) ?? "—")
            + (missing == 0 ? "" : " · \(missing) without a take")
    }

    func finishNote(_ setting: SceneFinish.Settings) -> String {
        let method = setting == .upscale ? "RTX VSR" : "RIFE · never across a cut"
        guard let lease = ProductionOperationQuote(rental: session.compute.rental) else {
            return method + " · priced in Compute"
        }
        return method + " · " + StudioMoney.perHour(lease.hourlyRate)
    }
}

extension ProductionProject {
    func chosenMovies(for sceneID: String, edit: SceneEdit) throws -> [ShotID: URL] {
        var movies: [ShotID: URL] = [:]
        for (shot, value) in edit.chosenTakeByShot {
            guard let id = UUID(uuidString: value)
            else { throw StudioError.message("Restore the chosen take receipt.") }
            let record = try take(sceneID: sceneID, shotID: shot, id: id)
            if let output = record.playableOutput {
                movies[shot] = try reviewMovieURL(output, sceneID: sceneID, shotID: shot, takeID: id)
            }
        }
        return movies
    }
}
