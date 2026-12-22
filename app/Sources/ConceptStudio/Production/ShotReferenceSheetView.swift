import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// Compact Cast-step summary row for opening the shot's Cast & World reference sheet editor.
struct ShotReferenceSheetStatusRow: View {
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let plan: ShotPlan
    let isReadOnly: Bool
    @State private var sheet: ShotReferenceSheet?
    @State private var loadError: String?
    @State private var presenting = false
    /// Found when the row reloads. The check reads the sheet and every panel picture, too much for each redraw.
    @State private var issues: [ShotReferenceSheet.ValidationIssue] = []

    private var summaryText: String {
        if loadError != nil { return "Unreadable reference sheet" }
        guard let approved = sheet?.approved else { return "Not approved yet" }
        if !issues.isEmpty {
            return "Needs fresh approval (\(issues.count) \(issues.count == 1 ? "issue" : "issues"))"
        }
        let count = approved.panels.count
        return "Approved · \(count) \(count == 1 ? "panel" : "panels") · \(approved.pixelWidth)×\(approved.pixelHeight)"
    }

    private struct ReloadKey: Equatable {
        let sceneID: String
        let shotID: String
        let revision: Int
        let routes: [ShotRoute]
        let assets: [ProductionAsset]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Reference sheet").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Text(summaryText)
                .font(.caption)
                .foregroundStyle(loadError != nil || !issues.isEmpty ? InstantPrint.attentionText : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(sheet?.approved == nil ? "Assemble reference sheet…" : "Inspect reference sheet…") {
                presenting = true
            }
            .controlSize(.small)
        }
        .task(id: ReloadKey(
            sceneID: scene.id, shotID: shot.id, revision: scene.revision, routes: plan.routes, assets: project.assets
        )) { reloadSheet() }
        .sheet(isPresented: $presenting, onDismiss: { reloadSheet() }, content: {
            ShotReferenceSheetEditor(
                project: project,
                scene: scene,
                shot: shot,
                plan: plan,
                isReadOnly: isReadOnly
            )
        })
    }

    private func reloadSheet() {
        do {
            sheet = try project.referenceSheet(sceneID: scene.id, shotID: shot.id)
            issues = sheet?.approved.map {
                project.validateApprovedReferenceSheet($0, scene: scene, shot: shot, plan: plan)
            } ?? []
            loadError = nil
        } catch {
            sheet = nil
            issues = []
            loadError = StudioSession.describe(error)
        }
    }
}

/// Offline preview, panel ordering, priority sizing, crop selection, and immutable approval sheet.
struct ShotReferenceSheetEditor: View {
    private enum DisplayMode: String, CaseIterable, Identifiable {
        case draft = "Draft preview"
        case approved = "Approved sheet"

        var id: Self {
            self
        }
    }

    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let plan: ShotPlan
    let isReadOnly: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var storedSheet: ShotReferenceSheet?
    @State private var draft = ShotReferenceSheet.Draft()
    @State private var persistedDraft: ShotReferenceSheet.Draft?
    @State private var loadError: String?
    @State private var displayMode: DisplayMode = .draft
    @State private var preview: ShotReferenceSheetComposer.Preview?
    @State private var previewError: String?
    @State private var approvedImage: CGImage?
    @State private var validationIssues: [ShotReferenceSheet.ValidationIssue] = []
    @State private var actionError: String?

    private var canEdit: Bool {
        !isReadOnly && loadError == nil
    }

    private var canvasSize: PixelSize {
        draft.canvasSize(defaultingTo: ShotReferenceSheet.canvas(for: shot, plan: plan))
    }

    private var hasUnapprovedChanges: Bool {
        guard let sheet = storedSheet else { return !draft.panels.isEmpty }
        var copy = sheet
        copy.draft = draft
        return !copy.draftMatchesApproved(canvas: canvasSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            HStack(alignment: .top, spacing: 16) {
                previewColumn.frame(maxWidth: .infinity)
                panelColumn.frame(width: 340)
            }
            .frame(maxHeight: .infinity)
            footer
        }
        .padding(18)
        .frame(width: 920, height: 640)
        .instantPrintGround()
        .task { loadInitialState() }
        .onChange(of: draft) { refreshPreview() }
        .onDisappear { _ = persistDraftIfEdited() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Cast & World reference sheet").font(.title3.weight(.semibold))
                Text(
                    "Priority subjects receive larger panels. Approved cuts are required for cast, outfits, and props; "
                        + "H3 RefPack bundles stay untouched."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if storedSheet?.approved != nil {
                Picker("View", selection: $displayMode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 240)
            }
        }
    }

    private var previewColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let loadError {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Reference sheet could not be opened")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(InstantPrint.attentionText)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(InstantPrint.attentionText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 8))
            }
            if !validationIssues.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Approved sheet needs fresh approval")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(InstantPrint.attentionText)
                    ForEach(validationIssues) { issue in
                        Text("• \(issue.message)")
                            .font(.caption)
                            .foregroundStyle(InstantPrint.attentionText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 8))
            }

            let imageToShow: CGImage? = displayMode == .approved ? approvedImage : preview?.image
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(InstantPrint.chip)
                if let imageToShow {
                    Image(decorative: imageToShow, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(6)
                } else if let previewError {
                    Text(previewError)
                        .font(.callout)
                        .foregroundStyle(InstantPrint.attentionText)
                        .multilineTextAlignment(.center)
                        .padding(18)
                } else {
                    Text("Add Cast & World pictures or a scene plate to compose the sheet.")
                        .font(.callout).foregroundStyle(.secondary).padding(18)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            statusStrip
        }
    }

    private var statusStrip: some View {
        HStack(spacing: 12) {
            Text("Canvas \(canvasSize.width)×\(canvasSize.height)").font(.caption.monospacedDigit())
            if let approved = storedSheet?.approved {
                Text("Approved digest \(approved.imageDigest.prefix(12))")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if hasUnapprovedChanges {
                    Text("Unapproved edits").font(.caption).foregroundStyle(InstantPrint.attentionText)
                }
                if !approved.wearerMap.isEmpty {
                    let wearers = approved.wearerMap.sorted(by: { $0.key < $1.key })
                        .map { "\($0.key)→\($0.value)" }.joined(separator: ", ")
                    Text("Wearers: \(wearers)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
        }
    }

    private var panelColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Panels (\(draft.panels.count))").font(.subheadline.weight(.semibold))
                Spacer()
                addPanelMenu.disabled(!canEdit)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    let rects = ShotReferenceSheetComposer.layout(
                        priorities: draft.panels.map(\.priority), canvas: canvasSize
                    )
                    let totalArea = Double(max(1, canvasSize.width * canvasSize.height))
                    ForEach(Array(draft.panels.enumerated()), id: \.element.id) { index, panel in
                        panelCard(
                            index: index,
                            panel: panel,
                            rect: rects.indices.contains(index) ? rects[index] : nil,
                            totalArea: totalArea
                        )
                    }
                }
            }
        }
    }

    private func panelCard(
        index: Int,
        panel: ShotReferenceSheet.DraftPanel,
        rect: ShotReferenceSheet.PixelRect?,
        totalArea: Double
    ) -> some View {
        let info = describePanel(panel)
        let areaPct = rect.map { Int((Double($0.width * $0.height) / totalArea * 100).rounded()) } ?? 0
        let pos = rect.map { r in
            let norm = ShotReferenceSheet.NormalizedRect(
                x: Double(r.x) / Double(canvasSize.width),
                y: Double(r.y) / Double(canvasSize.height),
                width: Double(r.width) / Double(canvasSize.width),
                height: Double(r.height) / Double(canvasSize.height)
            )
            return ShotReferenceSheetComposer.positionDescription(for: norm, totalPanels: draft.panels.count)
        } ?? ""

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(index + 1). \(info.title)").font(.callout.weight(.semibold)).lineLimit(1)
                Spacer()
                Text("\(pos) · \(areaPct)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(info.subtitle)
                .font(.caption)
                .foregroundStyle(info.hasError ? InstantPrint.attentionText : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let rect {
                Text("Crop: \(panel.crop.summary) · \(rect.width)×\(rect.height) px")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                Picker("Priority", selection: priorityBinding(for: index)) {
                    ForEach(ShotReferenceSheet.Priority.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .labelsHidden().controlSize(.small).frame(width: 94)
                .disabled(!canEdit)

                Menu(panel.crop == .full ? "Crop: Full" : "Crop: Custom") {
                    Button("Full frame") { setCrop(.full, at: index) }
                    Button("Upper body") { setCrop(.upperBody, at: index) }
                    Button("Portrait head") { setCrop(.portraitHead, at: index) }
                    Button("Center square") { setCrop(.centerSquare, at: index) }
                }
                .controlSize(.small).disabled(!canEdit)

                Spacer()
                Button { movePanel(from: index, offset: -1) } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(.borderless).disabled(!canEdit || index == 0)
                    .accessibilityLabel("Move panel earlier")
                Button { movePanel(from: index, offset: 1) } label: { Image(systemName: "arrow.down") }
                    .buttonStyle(.borderless).disabled(!canEdit || index + 1 >= draft.panels.count)
                    .accessibilityLabel("Move panel later")
                Button { removePanel(at: index) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).disabled(!canEdit)
                    .accessibilityLabel("Remove panel")
            }
        }
        .padding(9)
        .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 7))
    }

    private var addPanelMenu: some View {
        Menu {
            let visualAssets = project.assets.filter { $0.role.defaultMediaKind == .image && !$0.pictures.isEmpty }
            ForEach(visualAssets) { asset in
                if asset.pictures.count == 1, let picture = asset.pictures.first {
                    Button("\(asset.title) (\(picture.name))") {
                        addAssetPanel(asset: asset, picture: picture)
                    }
                } else {
                    Menu(asset.title) {
                        ForEach(asset.pictures) { picture in
                            Button(picture.name) { addAssetPanel(asset: asset, picture: picture) }
                        }
                    }
                }
            }
            if !scene.plates.isEmpty {
                Divider()
                ForEach(scene.plates, id: \.id) { plate in
                    Button("Plate: \(plate.name)") {
                        draft.panels.append(.init(source: .locationPlate(plateID: plate.id), priority: .supporting))
                        displayMode = .draft
                    }
                }
            }
        } label: {
            Label("Add panel", systemImage: "plus")
        }
        .controlSize(.small)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Reset from shot") {
                draft = project.suggestedReferenceSheetDraft(scene: scene, shot: shot, plan: plan)
                displayMode = .draft
            }
            .disabled(!canEdit)
            if let actionError {
                Text(actionError).font(.caption).foregroundStyle(InstantPrint.attentionText).lineLimit(2)
            } else if displayMode == .approved, storedSheet?.approved != nil {
                Text("Switch to Draft preview to approve a new sheet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") {
                if persistDraftIfEdited() { dismiss() }
            }
            Button(storedSheet?.approved == nil ? "Approve sheet" : "Approve updated sheet") {
                approveCurrentDraft()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canEdit || displayMode != .draft || preview == nil || draft.panels.isEmpty)
        }
    }
}

private extension ShotReferenceSheetEditor {
    func loadInitialState() {
        do {
            let existing = try project.referenceSheet(sceneID: scene.id, shotID: shot.id)
            loadError = nil
            storedSheet = existing
            let initial = existing?.draft ?? project.suggestedReferenceSheetDraft(scene: scene, shot: shot, plan: plan)
            draft = initial
            persistedDraft = initial
            displayMode = existing?.approved != nil ? .approved : .draft
            refreshApprovedState()
            refreshPreview()
        } catch {
            loadError = StudioSession.describe(error)
            storedSheet = nil
            draft = ShotReferenceSheet.Draft()
            persistedDraft = nil
            preview = nil
            previewError = nil
            approvedImage = nil
            validationIssues = []
        }
    }

    func persistDraftIfEdited() -> Bool {
        guard canEdit, let baseline = persistedDraft, draft != baseline else { return true }
        do {
            let saved = try project.saveReferenceSheetDraft(draft, sceneID: scene.id, shotID: shot.id)
            storedSheet = saved
            persistedDraft = draft
            actionError = nil
            return true
        } catch {
            actionError = StudioSession.describe(error)
            return false
        }
    }

    func refreshApprovedState() {
        guard let approved = storedSheet?.approved else {
            approvedImage = nil
            validationIssues = []
            return
        }
        validationIssues = project.validateApprovedReferenceSheet(approved, scene: scene, shot: shot, plan: plan)
        if let url = ReferenceAssetPaths.confinedURL(
            relativePath: approved.imagePath, in: project.directory, requireExisting: true
        ) {
            approvedImage = try? PlateImages.read(url, name: "Approved reference sheet")
        } else {
            approvedImage = nil
        }
    }

    func refreshPreview(clearActionError: Bool = true) {
        guard loadError == nil else {
            preview = nil
            previewError = nil
            return
        }
        if clearActionError { actionError = nil }
        guard !draft.panels.isEmpty else {
            preview = nil
            previewError = nil
            return
        }
        do {
            preview = try project.previewReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
            previewError = nil
        } catch {
            preview = nil
            previewError = StudioSession.describe(error)
        }
    }

    func approveCurrentDraft() {
        guard canEdit, displayMode == .draft, let reviewed = preview else { return }
        actionError = nil
        do {
            let saved = try project.approveReferenceSheet(
                scene: scene, shot: shot, plan: plan, draft: draft, reviewedPreview: reviewed
            )
            storedSheet = saved
            persistedDraft = draft
            displayMode = .approved
            refreshApprovedState()
        } catch {
            actionError = StudioSession.describe(error)
            refreshPreview(clearActionError: false)
            refreshApprovedState()
        }
    }

    func addAssetPanel(asset: ProductionAsset, picture: ProductionPicture) {
        let priority: ShotReferenceSheet.Priority = asset.role == .character ? .priority : .supporting
        draft.panels.append(.init(
            source: .assetPicture(assetSlug: asset.slug, pictureID: picture.id),
            priority: priority
        ))
        displayMode = .draft
    }

    func priorityBinding(for index: Int) -> Binding<ShotReferenceSheet.Priority> {
        Binding(
            get: { draft.panels.indices.contains(index) ? draft.panels[index].priority : .supporting },
            set: { newValue in
                guard draft.panels.indices.contains(index) else { return }
                draft.panels[index].priority = newValue
                displayMode = .draft
            }
        )
    }

    func setCrop(_ crop: ShotReferenceSheet.NormalizedRect, at index: Int) {
        guard draft.panels.indices.contains(index) else { return }
        draft.panels[index].crop = crop
        displayMode = .draft
    }

    func movePanel(from index: Int, offset: Int) {
        let destination = index + offset
        guard draft.panels.indices.contains(index), draft.panels.indices.contains(destination) else { return }
        draft.panels.swapAt(index, destination)
        displayMode = .draft
    }

    func removePanel(at index: Int) {
        guard draft.panels.indices.contains(index) else { return }
        draft.panels.remove(at: index)
        displayMode = .draft
    }

    func describePanel(
        _ panel: ShotReferenceSheet.DraftPanel
    ) -> (title: String, subtitle: String, hasError: Bool) {
        switch panel.source {
        case let .assetPicture(slug, pictureID):
            guard let asset = project.assets.first(where: { $0.slug == slug }) else {
                return (slug, "Missing asset in Cast & World", true)
            }
            guard let picture = asset.pictures.first(where: { $0.id == pictureID }) else {
                return (asset.name, "Selected picture is missing", true)
            }
            let wearer = asset.role == .outfit
                ? plan.routes.first { $0.slug == slug }?.wornBy.map { slug in
                    project.assets.first { $0.slug == slug }?.name ?? slug
                }
                : nil
            let wearerNote = wearer.map { " · Worn by \($0)" } ?? ""
            if asset.requiresCut, picture.approvedCut == nil {
                return (asset.name, "\(picture.name) · Approved cut required\(wearerNote)", true)
            }
            let sourceNote = picture.approvedCut != nil ? "Approved cut" : "Original"
            return (asset.name, "\(picture.name) · \(sourceNote)\(wearerNote)", false)
        case let .locationPlate(plateID):
            guard let plate = scene.plates.first(where: { $0.id == plateID }) else {
                return ("Plate", "Missing plate in scene", true)
            }
            return (plate.name, "Plate · \(plate.file)", false)
        }
    }
}
