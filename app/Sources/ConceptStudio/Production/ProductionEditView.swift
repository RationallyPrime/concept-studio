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
    @State private var selection: UUID?
    @State private var revision = 0
    @State private var canvas: ShotCanvas?
    @State private var mode = SceneExportMode.movie
    @State private var codec = SceneCodec.proRes
    @State private var showingExport = false
    @State private var exportCut: SceneCut?
    @State private var lastExport: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 18) {
                    SceneCutViewer(cut: cut, player: player)
                    exportSettings.frame(width: 204)
                }
                .foregroundStyle(InstantPrint.frameText)
                .padding(18).background(InstantPrint.frame)
                .environment(\.colorScheme, .dark)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(scene.name).font(InstantPrint.display(size: 24)).accessibilityAddTraits(.isHeader)
                            Text("Put the chosen takes in order, trim them, and export the finished scene.")
                                .font(.callout).foregroundStyle(InstantPrint.inkSecondary)
                        }
                        Spacer()
                        Menu("Add shot") {
                            ForEach(scene.shots) { shot in
                                Button(shot.name) { add(shot.id) }
                            }
                        }.fixedSize().disabled(edit == nil || scene.shots.isEmpty)
                    }
                    if let cut, !cut.placements.isEmpty {
                        strip(cut)
                        if let selected = cut.placements.first(where: { $0.id == selection }) {
                            placementControls(selected, in: cut)
                        }
                    } else if cut != nil {
                        Text("Add a shot to start the cut.").foregroundStyle(InstantPrint.inkSecondary)
                    }
                    if let lastExport {
                        Button("Show \(lastExport.lastPathComponent) in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([lastExport])
                        }.buttonStyle(.link).foregroundStyle(StudioStyle.accent)
                    }
                }
                .foregroundStyle(InstantPrint.ink).padding(18)
            }
        }
        .background(InstantPrint.ground).environment(\.colorScheme, .light)
        .task(id: revision) { await reload() }
        .onChange(of: session.compute.jobs.records.filter {
            if case let .productionFinish(sceneID, _) = $0.request { return sceneID == scene.id }
            return false
        }) { refresh() }
        .onDisappear { player.pause() }
        .sheet(isPresented: $showingExport) {
            if let cut = exportCut {
                SceneExportSheet(session: session, cut: cut, mode: mode, codec: codec) { lastExport = $0 }
            }
        }
        .preference(key: ShotPrimaryAction.self, value: .init(
            title: "Export scene…", disabled: cut?.placements.isEmpty != false
        ) {
            player.pause()
            exportCut = cut
            showingExport = true
        })
    }

    private var exportSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Export").font(.headline)
            Picker("Format", selection: $mode) {
                ForEach(SceneExportMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.radioGroup).labelsHidden()
            if mode != .fcpxml {
                Picker("Codec", selection: $codec) {
                    ForEach(SceneCodec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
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
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func strip(_ cut: SceneCut) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(Array(cut.placements.enumerated()), id: \.element.id) { index, item in
                    Button {
                        selection = item.id
                        player.pause()
                        player.seek(to: item.offset, toleranceBefore: .zero, toleranceAfter: .zero)
                    } label: {
                        ScenePlacementCard(item: item, ordinal: index + 1, selected: item.id == selection)
                    }.buttonStyle(.plain)
                        .draggable(item.id.uuidString)
                        .dropDestination(for: String.self) { strings, _ in
                            guard let value = strings.first, let id = UUID(uuidString: value),
                                  let edit, edit.placements.contains(where: { $0.placementID == id })
                            else { return false }
                            move(id, to: index)
                            return true
                        }
                }
            }.padding(3)
        }.accessibilityLabel("Placements in edit order")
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
                Button("Remove") { save { $0.placements.removeAll { $0.placementID == item.id } } }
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
                    save { updated in
                        guard let index = updated.placements.firstIndex(where: { $0.placementID == item.id })
                        else { return }
                        updated.placements[index].finishSettings = settings
                    }
                }
            }
            if item.url != nil {
                SceneTrimControls(placement: item) { first, last in
                    save { try $0.trim(item.id, first: first, last: last, frameCount: item.frameCount) }
                }.id(item.id)
            } else if let original = edit?.placements.first(where: { $0.placementID == item.id }),
                      original.inFrame != nil || original.outFrameExclusive != nil {
                Button("Reset trim to full length") {
                    save { try $0.trim(item.id, first: 0, last: item.frameCount - 1, frameCount: item.frameCount) }
                }
            }
        }
    }

    private func add(_ shot: ShotID) {
        save { selection = $0.append(shotID: shot) }
    }

    private func repeatPlacement(_ id: UUID) {
        save { selection = $0.repeatPlacement(id) }
    }

    private func move(_ id: UUID, to index: Int) {
        save { $0.move(id, to: index) }
    }

    private func save(_ mutate: (inout SceneEdit) throws -> Void) {
        guard let edit else { return }
        do {
            var updated = edit
            try mutate(&updated)
            try project.updatePlacements(for: scene.id, edit: edit, placements: updated.placements)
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
            let selected = resolved.placements.first { $0.id == selection } ?? resolved.placements.first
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
