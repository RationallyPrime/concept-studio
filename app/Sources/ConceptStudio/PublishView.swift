import ConceptCore
import SwiftUI

struct PublishView: View {
    @Bindable var session: StudioSession
    @State private var showingSceneBundle = false
    @State private var referenceAssetSelection: ReferenceSelection?

    private struct ReferenceSelection: Identifiable {
        let id = UUID()
        let concept: Concept
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
                if let project = session.project { datasetSummary(project) }
                if session.unsavedCaptionCount > 0 {
                    HStack(spacing: 12) {
                        StudioNotice(
                            "\(session.unsavedCaptionCount) caption edits are not saved. "
                                + "Publishing uses saved captions, so return to Review to save those edits.",
                            symbol: "pencil"
                        )
                        Button("Review unsaved edits") { session.step = .review }
                    }
                }
                Divider()
                if session.gpu.usesLocalDataset {
                    StudioSection(title: "Upload directly to your cloud GPU") {
                        Text("Check your saved training data here, then rent a "
                            + "cloud GPU and start training. The app uploads your included targets directly over its "
                            + "authenticated connection. No dataset account is required.")
                        Text("Up to 2 GiB per file and 20 GiB per dataset. "
                            + "Some starting models still require their own account or license access.")
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                } else {
                    StudioSection(
                        title: "Choose the destination",
                        subtitle: "Use a dataset in your own Hugging Face account."
                    ) {
                        TextField("Hugging Face owner/dataset", text: $session.repoID).textFieldStyle(.roundedBorder)
                        Toggle("Private dataset", isOn: $session.privateDataset)
                            .disabled(session.project?.job.adultContent == true)
                        Text("Private datasets are visible only to accounts with access. "
                            + "Keep this on for private images and clips.")
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }.disabled(session.busy)
                }
                HuggingFaceAccountView(session: session)
                Divider()
                referenceAssetsSection
                StudioTermsHelp(terms: [.dataset, .datasetRevision, .keychain, .cloudGPU, .gatedModel])
                Text(
                    "Continue to Cloud GPU to choose one for training and review its price. "
                        + "Training uses your saved captions and included media."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 12)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                HStack(spacing: 12) {
                    Button(
                        session.demoMode ? "Simulate dataset upload"
                            : session.gpu.usesLocalDataset ? "Check training data" : "Publish dataset",
                        systemImage: "arrow.up.doc"
                    ) {
                        session.publish()
                    }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(session.gpu.usesLocalDataset
                        ? "Check saved training data (⌘↩)" : "Publish the dataset (⌘↩)")
                    .disabled(session.busy
                        || (!session.demoMode && !session.gpu.usesLocalDataset && session.repoID.isEmpty))
                    if session.busy { ProgressView(session.message).controlSize(.small) }
                }
                Text(publishActionNote)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(InstantPrint.ground)
        }
        .onAppear { session.preparePublishing() }
        .onChange(of: session.providerCredentialRevision) { _, _ in session.preparePublishing() }
        .sheet(isPresented: $showingSceneBundle) { SceneBundleSheet(session: session) }
        .sheet(item: $referenceAssetSelection) { ReferenceAssetSheet(session: session, concept: $0.concept) }
    }

    private var referenceAssetsSection: some View {
        let concepts = session.project?.job.concepts ?? []
        let builtCount = session.projectState.latestBuiltReferenceAssetsBySlug.count
        return StudioSection(
            title: "Reference assets & bundles",
            subtitle: "Encode MiniMax H3 RefPack and v5 RefMod assets on an AI Toolkit cloud GPU (~5–15 s, "
                + "no LoRA training), or merge built RefPacks into a scene bundle locally with zero GPU cost."
        ) {
            HStack(spacing: 10) {
                Button("Reference assets & bundles…", systemImage: "shippingbox") {
                    showingSceneBundle = true
                }
                .disabled(session.project == nil || session.busy)
                if concepts.count == 1, let only = concepts.first {
                    Button("Configure \(only.trigger)…", systemImage: "square.stack.3d.up") {
                        referenceAssetSelection = ReferenceSelection(concept: only)
                    }
                    .disabled(session.busy || session.editing)
                } else if concepts.count > 1 {
                    Menu("Configure concept…", systemImage: "square.stack.3d.up") {
                        ForEach(concepts, id: \.trigger) { concept in
                            Button(concept.trigger) {
                                referenceAssetSelection = ReferenceSelection(concept: concept)
                            }
                        }
                    }
                    .disabled(session.busy || session.editing)
                }
                if builtCount > 0 {
                    PrintStateChip(state: .other("\(builtCount) built"))
                }
            }
        }
    }

    private var publishActionNote: String {
        if session.demoMode {
            return "Offline simulation: no files leave your Mac and no money is spent."
        }
        if session.gpu.usesLocalDataset {
            return "Checks the included targets and saved captions on your Mac. Does not rent a cloud GPU."
        }
        return "Uploads to your own account. This action does not rent a cloud GPU."
    }

    private func datasetSummary(_ project: StudioProject) -> some View {
        let captioned = session.publishingImages.count(where: { !$0.caption.isEmpty })
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 36) {
                printStack(session.publishingImages)
                HStack(alignment: .top, spacing: 30) {
                    PrintFigure(value: "\(session.publishingImages.count)", label: "samples")
                    PrintFigure(value: "\(captioned)", label: "captions")
                    PrintFigure(value: "\(session.publishingImages.filter(\.isFinal).count)", label: "final")
                }
                Spacer(minLength: 0)
            }
            if !session.uncaptionedPublishingImages.isEmpty {
                StudioNotice("\(session.uncaptionedPublishingImages.count) samples have no caption "
                    + (session.projectState.includeUncaptioned ? "and will be included." : "and will be left out."))
                Toggle("Include them anyway", isOn: Binding(
                    get: { session.projectState.includeUncaptioned },
                    set: { value in session.updateProjectState { $0.includeUncaptioned = value } }
                )).disabled(session.busy)
                DisclosureGroup("Samples without captions") {
                    ForEach(session.uncaptionedPublishingImages) { image in Text(image.id) }
                }
            }
            let omitted = project.allMedia.filter { image in
                project.excludedImages.contains { $0.id == image.id } || session.projectState.notSure[image.id] != nil
            }
            if !omitted.isEmpty {
                DisclosureGroup("\(omitted.count) excluded or Not sure samples will be left out") {
                    ForEach(omitted) { image in Text(image.id) }
                }
            }
            Text("\(session.publishingImages.count) samples ready to publish")
                .font(.callout)
            DisclosureGroup("What gets uploaded") {
                Text(
                    "The upload contains your included training images or selected video segments, their saved "
                        + "captions and the project configuration. Approved crops replace the full images. "
                        + "Excluded samples, editing originals and mapping references are omitted."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText).padding(.top, 12)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func printStack(_ images: [ProjectImage]) -> some View {
        let shown = Array(images.prefix(8))
        return ZStack(alignment: .topLeading) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, image in
                VStack(spacing: 0) {
                    TrainingTargetPreview(url: image.url, fill: true).frame(width: 96, height: 96).clipped()
                        .mediaViewerPreview(.project(image.id), among: MediaViewerItem.projects(images))
                    Color.clear.frame(width: 96, height: 22)
                }
                .padding([.horizontal, .top], 5)
                .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 3))
                .shadow(color: .black.opacity(0.14), radius: 2, x: 0, y: 1)
                .offset(x: CGFloat(shown.count - 1 - index) * 14)
                .zIndex(Double(index))
            }
        }
        .frame(width: 106 + CGFloat(max(shown.count - 1, 0)) * 14, height: 128, alignment: .topLeading)
        .environment(\.colorScheme, .light)
        .accessibilityElement().accessibilityLabel("\(images.count) included samples")
    }
}
