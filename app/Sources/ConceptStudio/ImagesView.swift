import ConceptCore
import SwiftUI

struct ImagesView: View {
    @Bindable var session: StudioSession
    @State private var showApplePhotos = false
    @State private var showHub = false
    @State private var showDuplicateExclusions = false
    @State private var showOutliers = false
    @State private var warningsOnly = false
    @State private var editingMedia: ProjectImage?
    @State private var maskingMedia: ProjectImage?
    @State private var pendingLossMaskMedia: ProjectImage?
    @State private var isDropTargeted = false
    @State private var confirmUndo = false
    @State private var upscaling: UpscaleChoice?

    private var canDropMedia: Bool {
        !session.busy && !session.demoMode && session.project != nil
    }

    private var images: [ProjectImage] {
        session.project?.allMedia ?? []
    }

    private var warningCount: Int {
        images.count { !(session.analyses[$0.id]?.warnings ?? []).isEmpty }
    }

    private var visibleImages: [ProjectImage] {
        images.filter { !warningsOnly || !(session.analyses[$0.id]?.warnings ?? []).isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
                importBar
                Divider()
                if images.isEmpty {
                    ContentUnavailableView(
                        "Add your first images or clips",
                        systemImage: "photo.on.rectangle",
                        description: Text(
                            "Drag folders, images, or clips here, or use one of the import options above."
                        )
                    )
                } else {
                    if !duplicateGroups.isEmpty { duplicateSection }
                    if !session.pendingUpscales.isEmpty { UpscaleReviewSection(session: session) }
                    gallery
                }
                StudioIntroduction(preferences: session.preferences)
                Divider()
                StudioSection(
                    title: "Before spending on training",
                    subtitle: session.project?.job.concepts.isEmpty == true
                        ? "Get general quality advice now. Add a concept for coverage-specific feedback."
                        : "Ask for advice on the set as a whole."
                ) {
                    Button("Ask for dataset advice", systemImage: "sparkles") { session.datasetCritique() }
                        .disabled(session.busy || images.isEmpty)
                    Text(session.demoMode ? "Prepared demo advice; no model called." : session.assistantProviderNotice)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    if !session.datasetAdvice.isEmpty {
                        Text(session.datasetAdvice).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 740, alignment: .leading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if isDropTargeted, canDropMedia {
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(InstantPrint.developer.opacity(0.06))
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(InstantPrint.developer, lineWidth: 2.5)
                    Label("Drop folders, images, or clips to import", systemImage: "square.and.arrow.down")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(InstantPrint.ink)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(InstantPrint.paper, in: Capsule())
                        .overlay(Capsule().strokeBorder(InstantPrint.developer, lineWidth: 1.5))
                        .shadow(color: .black.opacity(0.12), radius: 4, x: 0, y: 2)
                        .padding(.top, 16)
                }
                .padding(4)
                .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let fileURLs = urls.filter(\.isFileURL)
            guard canDropMedia, !fileURLs.isEmpty else { return false }
            session.importDroppedMedia(fileURLs)
            return true
        } isTargeted: { targeted in
            isDropTargeted = canDropMedia && targeted
        }
        .sheet(isPresented: $showApplePhotos) {
            ApplePhotosBrowserSheet(session: session)
        }
        .sheet(
            item: $editingMedia,
            onDismiss: {
                guard let pending = pendingLossMaskMedia else { return }
                pendingLossMaskMedia = nil
                maskingMedia = session.project?.allMedia.first(where: { $0.id == pending.id }) ?? pending
            },
            content: { media in
                MediaEditorView(session: session, media: media) {
                    pendingLossMaskMedia = media
                }
            }
        )
        .sheet(item: $maskingMedia) { media in TrainingLossMaskEditor(session: session, media: media) }
        .sheet(item: $upscaling) { choice in UpscaleSheet(session: session, selection: choice.ids) }
        .confirmationDialog("Undo this target edit and discard its unsaved caption edits?", isPresented: $confirmUndo) {
            Button("Undo target edit and discard edits", role: .destructive) { session.undoMediaCuration() }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(isPresented: $showHub) {
            HubDatasetSheet { session.importHub($0) }
        }
        .sheet(isPresented: $showDuplicateExclusions) {
            DuplicateExclusionSheet(session: session, groups: includedDuplicateGroups)
        }
        .sheet(isPresented: $showOutliers) { PhotoOutliersSheet(session: session) }
    }

    private func importFolder() {
        if let folder = ProjectAccess.chooseFolder(prompt: "Import images or clips") { session.importFolder(folder) }
    }

    @ViewBuilder private var importButtons: some View {
        Button("Import folder…", systemImage: "folder", action: importFolder)
            .modifier(PrimaryWhenEmpty(empty: images.isEmpty, action: importFolder))
            .help("Import a folder of images or clips (⌘↩)")
        Button("Choose images or clips…") { session.importImages(ProjectAccess.chooseMedia()) }
        Button("Apple Photos…", systemImage: "photo") { showApplePhotos = true }
            .disabled(session.demoMode)
            .help(
                session.demoMode
                    ? "Close the demo to import from Apple Photos."
                    : "Browse Apple Photos albums and import images or clips."
            )
        TrainingPictureAction(session: session, original: nil)
        Button("Hugging Face dataset…") { showHub = true }
    }

    private var duplicateGroups: [[ProjectImage]] {
        DuplicateCuration.groups(images: images, analyses: session.analyses)
    }

    private var includedDuplicateGroups: [[ProjectImage]] {
        duplicateGroups.map { $0.filter { session.project?.isIncluded($0.id) == true } }
            .filter { $0.count > 1 }
    }

    private var duplicateSection: some View {
        StudioSection(
            title: "Duplicate and similar groups",
            subtitle: "Compare these samples and choose which to include."
        ) {
            Button("Exclude duplicates…") { showDuplicateExclusions = true }
                .disabled(session.busy || session.editing || includedDuplicateGroups.isEmpty)
                .help("Choose copies to exclude, keeping the highest-resolution sample in each group by default.")
            ForEach(duplicateGroups, id: \.first?.id) { group in
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        ForEach(group) { image in
                            VStack(alignment: .leading, spacing: 8) {
                                PhotoView(url: image.url).frame(width: 150, height: 120)
                                    .mediaViewerPreview(.project(image.id), among: MediaViewerItem.projects(group))
                                Text(image.id).font(.caption).lineLimit(1)
                                Toggle("Include", isOn: Binding(
                                    get: { session.project?.isIncluded(image.id) == true },
                                    set: { session.includeMedia(image.id, included: $0) }
                                )).toggleStyle(.checkbox).disabled(session.busy || session.editing)
                            }.frame(width: 150)
                        }
                    }
                }
            }
        }
    }

    private var importBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add training images or clips").font(.system(size: 13.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { importButtons }
                VStack(alignment: .leading, spacing: 10) { importButtons }
            }.disabled(session.busy)
        }
    }

    private var galleryCounts: some View {
        Text(
            "\(session.project?.images.count ?? 0) included · "
                + "\(session.project?.excludedImages.count ?? 0) excluded"
                + (warningCount > 0 ? " · \(warningCount) with warnings" : "")
        )
        .font(.system(size: 13.5, weight: .semibold)).monospacedDigit()
    }

    @ViewBuilder private var galleryActions: some View {
        Button("Undo curation") {
            let replaced = session.project?.curationUndo.last?.replacedIDs ?? []
            if images.contains(where: { replaced.contains($0.id) && session.hasUnsavedCaption(for: $0) }) {
                confirmUndo = true
            } else { session.undoMediaCuration() }
        }
        .disabled(session.busy || session.editing || session.project?.curationUndo.isEmpty != false)
        Button("Upscale and restore…", systemImage: "arrow.up.backward.and.arrow.down.forward") {
            upscaling = UpscaleChoice(ids: Set(session.upscaleSuggestions))
        }
        .disabled(session.busy || session.editing || session.project?.images.isEmpty != false)
        .help("Enlarge and repair low-quality images and clips with SeedVR2 on a cloud GPU")
        Button("Bring outliers into line…", systemImage: "slider.horizontal.3") { showOutliers = true }
            .disabled(session.busy || session.editing)
            .help("Match inconsistent exposure and colour across your photos without modifying originals.")
    }

    private var warningsToggle: some View {
        Toggle("Show warnings only", isOn: $warningsOnly)
            .toggleStyle(.checkbox).disabled(warningCount == 0 && !warningsOnly)
    }

    private var gallery: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    galleryCounts
                    galleryActions
                    Spacer()
                    warningsToggle
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        galleryCounts
                        Spacer()
                        warningsToggle
                    }
                    HStack(spacing: 10) { galleryActions }
                }
            }.font(.callout)
            if visibleImages.isEmpty {
                ContentUnavailableView("No media with warnings to show", systemImage: "photo.on.rectangle")
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 190), spacing: 16, alignment: .top)],
                    alignment: .leading,
                    spacing: 18
                ) {
                    ForEach(visibleImages) { image in curationPrint(image) }
                }
            }
        }
    }

    private func curationPrint(_ image: ProjectImage) -> some View {
        let included = session.project?.isIncluded(image.id) == true
        let warnings = session.analyses[image.id]?.warnings ?? []
        let isVideo = Sources.isVideo(Sources.suffix(of: image.id))
        let locked = session.busy || session.editing
        let upscaled = session.upscaleRecord(for: image.id)
        return VStack(alignment: .leading, spacing: 0) {
            TrainingTargetPreview(url: image.url, fill: true)
                .frame(maxWidth: .infinity).frame(height: 150).clipped().pictureMark(image.url)
                .mediaViewerPreview(.project(image.id), among: MediaViewerItem.projects(visibleImages))
                .opacity(included ? 1 : 0.55)
                .overlay { if !included { StrikeLine() } }
                .overlay(alignment: .topTrailing) {
                    if isVideo {
                        Image(systemName: "video.fill").font(.system(size: 11)).foregroundStyle(.white)
                            .padding(5).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                            .padding(6).accessibilityLabel("Clip")
                    }
                }
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Text(image.id).font(.system(size: 13, weight: .semibold)).foregroundStyle(InstantPrint.ink)
                        .lineLimit(1).truncationMode(.middle).help(image.id)
                    Spacer(minLength: 4)
                    Button {
                        editingMedia = image
                    } label: {
                        Image(systemName: isVideo ? "timeline.selection" : "crop")
                    }
                    .buttonStyle(.plain).foregroundStyle(InstantPrint.inkSecondary)
                    .disabled(locked || !included)
                    .help(isVideo ? "Preview and trim clip…" : "Edit photo, crop, and colour…")
                    .accessibilityLabel(isVideo ? "Preview and trim \(image.id)" : "Edit photo \(image.id)")
                }
                Toggle("Include in training", isOn: Binding(
                    get: { included },
                    set: { session.includeMedia(image.id, included: $0) }
                ))
                .toggleStyle(.checkbox).font(.system(size: 12.5)).foregroundStyle(InstantPrint.ink)
                .disabled(locked)
                if session.projectState.notSure[image.id] != nil {
                    PrintStateChip(state: .other("Not sure"))
                        .help(session.projectState.notSure[image.id] ?? "Review this sample in Mapping.")
                }
                if let upscaled {
                    PrintStateChip(state: .other("Upscaled · \(upscaled.model.title)"))
                        .help("Upscaled from \(upscaled.originalID). Put back original restores it.")
                } else if session.upscaleTarget.isBelow(session.analyses[image.id]) {
                    PrintStateChip(state: .other("Below \(session.upscaleTarget.shortSide) px"))
                        .help(
                            "Smaller than the largest size you train at. Upscale and restore can enlarge it."
                        )
                }
                ForEach(warnings, id: \.self) { warning in
                    VStack(alignment: .leading, spacing: 4) {
                        PrintStateChip(state: .attention(nil))
                        Text(warning).font(.system(size: 11.5)).foregroundStyle(InstantPrint.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 7).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(InstantPrint.attention.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 8)
        }
        .padding([.horizontal, .top], 6)
        .background(warnings.isEmpty ? InstantPrint.paper : InstantPrint.attentionWash)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
        .environment(\.colorScheme, .light)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if included, !locked { editingMedia = image } }
        .contextMenu { curationMenu(image) }
    }

    @ViewBuilder private func curationMenu(_ image: ProjectImage) -> some View {
        let included = session.project?.isIncluded(image.id) == true
        let isVideo = Sources.isVideo(Sources.suffix(of: image.id))
        let locked = session.busy || session.editing
        let upscaled = session.upscaleRecord(for: image.id)
        Button(isVideo ? "Preview and trim clip…" : "Edit photo, crop, and colour…") { editingMedia = image }
            .disabled(locked || !included)
        Button(included ? "Exclude from training" : "Include in training") {
            session.includeMedia(image.id, included: !included)
        }.disabled(locked)
        if !isVideo {
            Button("Mask other people out of training…") { maskingMedia = image }
                .disabled(locked || !included)
            ForEach(session.project?.job.concepts ?? [], id: \.trigger) { concept in
                Button("Use as reference photo for \(concept.trigger)") {
                    session.useAsReference(image: image, trigger: concept.trigger)
                }.disabled(locked)
            }
        }
        Divider()
        Button("Upscale and restore…") { upscaling = UpscaleChoice(ids: [image.id]) }
            .disabled(locked || !included)
        if upscaled != nil {
            Button("Put back original") { session.revertUpscale(image.id) }.disabled(locked)
        }
    }
}

private struct UpscaleChoice: Identifiable {
    let id = UUID()
    let ids: Set<String>
}

private struct PrimaryWhenEmpty: ViewModifier {
    let empty: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if empty {
            content.buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
        } else {
            // A system-styled button carrying a Return shortcut becomes the window's default button and AppKit
            // draws it in the system accent (blue). Once photos are in, the shortcut moves to an invisible twin.
            content.background {
                Button("Import folder…", action: action)
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
