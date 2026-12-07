import PrevisCore
import ShotsMedia
import SwiftUI

struct CastAssetPage: View {
    @Bindable var session: StudioSession
    let asset: ProductionAsset
    let project: ProductionProject
    let build: ReferenceAssetRecord?
    let refresh: () -> Void

    @State private var editing = false
    @State private var reviewing = false
    private enum BuildAction: String, Identifiable {
        case prepare, restore
        var id: Self {
            self
        }
    }

    @State private var buildAction: BuildAction?
    @State private var pictureFiles: [URL] = []
    @State private var destination = ""
    @State private var progress = ""
    @State private var buildEntry: ReferenceLibraryEntry?
    /// Bumped when the build sheet closes: restoring source media changes the files the entry is derived
    /// from without changing the build record.
    @State private var buildSheetClosings = 0
    private struct BuildEntryKey: Equatable {
        let build: ReferenceAssetRecord?
        let closings: Int
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(asset.name).font(InstantPrint.display(size: 28)).accessibilityAddTraits(.isHeader)
                        Text(asset.role.title).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Edit asset…") { editing = true }
                }
                if !asset.description.isEmpty { Text(asset.description) }
                adapterSection
                pictures
                referenceBuild
                usedIn
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $editing) { CastAssetEditor(session: session, asset: asset) { _ in } }
        .sheet(isPresented: $reviewing) {
            CharacterCutReview(inputs: pictureFiles.map {
                ReferenceAssetBuildInput(sampleID: $0.lastPathComponent, fileURL: $0, kind: .image)
            }) { cuts in savePictures(cuts: cuts.files) }
        }
        .sheet(item: $buildAction, onDismiss: { buildSheetClosings += 1 }, content: buildSheet)
        .task(id: BuildEntryKey(build: build, closings: buildSheetClosings)) {
            buildEntry = await Task.detached(priority: .userInitiated) { [build, directory = project.directory] in
                build.map { ReferenceLibraryEntry(asset: $0, in: directory) }
            }.value
        }
        .task(id: asset.adapterID) { loadDestination() }
    }

    private func buildSheet(_ action: BuildAction) -> some View {
        let restoring = action == .restore ? buildEntry : nil
        return ProjectReferenceEditor(
            session: session, directory: project.directory, productionAsset: asset, entry: restoring,
            restoration: restoring.map { ReferenceSourceRestoration(entry: $0, owner: nil, conceptConfig: nil) },
            onBuild: refresh
        )
    }

    private var adapterSection: some View {
        StudioSection(title: "Adapter") {
            Picker("Linked adapter", selection: Binding(get: { asset.adapterID }, set: { link($0) })) {
                Text("None").tag(nil as UUID?)
                if let id = asset.adapterID, !session.adapterLibrary.entries.contains(where: { $0.id == id }) {
                    Text("Unlinked library folder").tag(Optional(id))
                }
                ForEach(session.adapterLibrary.entries) { entry in Text(entry.name).tag(Optional(entry.id)) }
            }
            if let id = asset.adapterID {
                if !destination.isEmpty { Text(destination).font(.callout).foregroundStyle(.secondary) }
                if session.adapterLibrary.entries.contains(where: { $0.id == id }) {
                    Button("Open the training journey") { session.openAdapter(id) }
                } else {
                    Button("Reconnect adapter folder…") {
                        if let folder = ProjectAccess.chooseFolder(prompt: "Link adapter") {
                            session.relinkAdapter(id, to: folder)
                        }
                    }
                }
            }
        }
    }

    private var pictures: some View {
        StudioSection(title: "Reference pictures") {
            if asset.role.defaultMediaKind == .image {
                Button("Add pictures…", systemImage: "photo.badge.plus") {
                    pictureFiles = ProjectAccess.chooseImages()
                    guard !pictureFiles.isEmpty else { return }
                    if asset.role == .character { reviewing = true } else { savePictures(cuts: [:]) }
                }
            }
            if !asset.pictures.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 220))], alignment: .leading) {
                    ForEach(asset.pictures) { picture in
                        CastPicturePrint(picture: picture, directory: project.directory, role: asset.role)
                    }
                }
            } else if let source = buildEntry?.previewURL {
                PrintPanel(padding: 6) {
                    PhotoView(url: source, fill: false).frame(height: 128)
                    Text("Build preview").font(.caption)
                }.frame(maxWidth: 220)
            }
        }
    }

    private var referenceBuild: some View {
        StudioSection(title: "Reference build") {
            if let buildEntry {
                Text("RefPack \(buildEntry.refPackTokens) tokens · RefMod \(buildEntry.refModTokens) tokens")
                    .monospacedDigit()
                if let request = buildEntry.rebuildRequest {
                    Button("Rebuild with saved source media") {
                        session.buildReferenceAsset(
                            request, in: project.directory, onProgress: { progress = $0 },
                            onSuccess: { _ in progress = ""; refresh() },
                            onFailure: { progress = ""; session.errorMessage = $0 },
                            onCancelled: { progress = "" }
                        )
                    }.disabled(session.busy || session.gpu.referenceAssetUnavailableReason != nil)
                } else {
                    Text("The build is missing source media. Add its original files to rebuild.")
                    Button("Restore missing source media…") { buildAction = .restore }
                }
            }
            Button(buildEntry == nil ? "Prepare reference build…" : "Prepare new reference build…") {
                buildAction = .prepare
            }.disabled(session.busy)
            if !progress.isEmpty { ProgressView(progress) }
            if let rate = session.gpu.referenceAssetHourlyRate {
                Text("Uses your running cloud GPU at \(StudioMoney.perHour(rate)).").font(.caption)
            }
        }
    }

    private var usedIn: some View {
        let scenes = project.scenes.filter { !asset.usedShots(in: $0).isEmpty }
        return StudioSection(title: "Used in") {
            if scenes.isEmpty { Text("No shots use this asset yet.").foregroundStyle(.secondary) }
            ForEach(scenes) { scene in
                Text(scene.name).font(.headline)
                ForEach(asset.usedShots(in: scene)) { shot in
                    Button(shot.name) { session.openScene(scene.id, shotID: shot.id) }
                }
            }
        }
    }

    private func savePictures(cuts: [URL: URL]) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.addPictures(pictureFiles, cuts: cuts, to: asset.id)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func link(_ id: UUID?) {
        guard var current = session.production, current.id == project.id else { return }
        var linked = asset
        linked.adapterID = id
        do {
            try current.storeAsset(linked)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func loadDestination() {
        destination = ""
        guard let id = asset.adapterID else { return }
        do {
            let record = try session.adapterLibrary.trainingRecord(for: id)
            destination = record.latestAdapterResult.map { "\($0.runID) · \($0.summary)" } ?? "No training result yet."
        } catch { destination = "Reconnect the adapter folder to see its training results." }
    }
}

private struct CastPicturePrint: View {
    let picture: ProductionPicture
    let directory: URL
    let role: ReferenceAssetRole
    @State private var estimate: ReferenceVisualEstimate?
    @State private var note = ""

    var body: some View {
        let source = try? picture.source(in: directory)
        return PrintPanel(padding: 6) {
            VStack(alignment: .leading, spacing: 5) {
                if let source { PhotoView(url: source, fill: true).frame(height: 100).clipped() }
                Text(picture.name).font(.caption.weight(.semibold)).lineLimit(1)
                Text(picture.approvedCut == nil ? "Original" : "Approved on white").font(.caption)
                if let estimate {
                    Text("Estimated RefPack \(estimate.refPackTokens) · RefMod \(estimate.refModTokens) tokens")
                        .font(.caption2).monospacedDigit()
                }
                if !note.isEmpty {
                    Label(note, systemImage: "exclamationmark.triangle").font(.caption)
                        .padding(4).background(InstantPrint.attention)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: source) {
            guard let source else { note = "Picture missing. Add its original file."; return }
            do {
                let size = try await MediaViewerFileInfo.read(source)
                estimate = ReferenceTokenCalculator.estimateStill(width: size.width, height: size.height)
                if role == .character {
                    let angle = await Task.detached(priority: .utility) { ReferenceFaceAudit.detectAngle(for: source) }
                        .value
                    note = angle == .unknown ? "Face angle unavailable. Check that one face is clearly visible." : ""
                }
            } catch { note = "Picture cannot be read. Add a readable copy." }
        }
    }
}
