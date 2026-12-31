import SwiftUI

struct CaptionSaveAction {
    let save: () -> Void
    let disabled: Bool
}

private struct CaptionSaveActionKey: FocusedValueKey {
    typealias Value = CaptionSaveAction
}

extension FocusedValues {
    var captionSaveAction: CaptionSaveAction? {
        get { self[CaptionSaveActionKey.self] }
        set { self[CaptionSaveActionKey.self] = newValue }
    }
}

struct ReviewView: View {
    @Bindable var session: StudioSession
    @Environment(\.openMediaViewer) private var openMediaViewer
    @FocusState private var openedPreviewFocused: Bool
    @FocusState private var editingCaption: Bool
    @State private var filter = ReviewFilter.all
    @State private var selectionAnchor: String?
    @State private var comparingImage: ProjectImage?
    @State private var sideA = ComparisonChoice(kind: "", model: "")
    @State private var sideB = ComparisonChoice(kind: "", model: "")
    @State private var resultA = ""
    @State private var resultB = ""
    @State private var comparing = false

    struct ComparisonChoice: Equatable {
        var kind: String
        var model: String
    }

    private var images: [ProjectImage] {
        session.project?.images ?? []
    }

    private var media: [ProjectImage] {
        images + (session.project?.excludedImages ?? [])
    }

    private var triggers: [String] {
        session.project?.job.concepts.map(\.trigger) ?? []
    }

    private var selection: Set<String> {
        session.reviewSelection.intersection(shown.map(\.id))
    }

    func state(of image: ProjectImage) -> PrintState {
        if session.project?.excludedImages.contains(where: { $0.id == image.id }) == true { return .excluded }
        if session.hasUnsavedCaption(for: image) { return .edited }
        if image.isFinal { return .final }
        if let note = image.notes.first { return .attention(note) }
        if image.captionState.needsAttention { return .attention(nil) }
        if session.project?.mediaState.editedCaptions.contains(image.id) == true { return .edited }
        return .other(image.captionState.label)
    }

    private var shown: [ProjectImage] {
        media.filter { filter.matches(state(of: $0)) }
    }

    private var lead: ProjectImage? {
        if selection.count <= 1, let id = selection.first, let image = shown.first(where: { $0.id == id }) {
            return image
        }
        return shown.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            filterBar
            GeometryReader { geometry in
                ScrollView {
                    if media.isEmpty {
                        ContentUnavailableView(
                            "No samples to review",
                            systemImage: "photo.on.rectangle",
                            description: Text("Add photos or clips on Images, then write captions on Captioning.")
                        )
                    } else if shown.isEmpty {
                        ContentUnavailableView(
                            filter == .notFinal ? "Every sample is final" : "No \(filter.title.lowercased()) samples",
                            systemImage: filter == .notFinal ? "checkmark.circle" : "photo.on.rectangle",
                            description: Text("Switch to All to review or edit any caption.")
                        )
                    } else {
                        contactSheet(size: geometry.size).padding(.bottom, 12)
                    }
                }
                .scrollIndicators(.automatic)
            }
        }
        .padding(.horizontal, 18).padding(.top, 14)
        .instantPrintGround()
        .focusedSceneValue(\.captionSaveAction, saveAction)
        .sheet(item: $comparingImage) { image in comparisonSheet(for: image) }
        .onAppear {
            if selection.isEmpty, let id = session.selectedImageID ?? images.first?.id {
                session.reviewSelection = [id]
            }
            if selectionAnchor == nil {
                selectionAnchor = lead?.id
            }
            if sideA.kind.isEmpty { sideA = ComparisonChoice(kind: session.endpointKind, model: session.modelName) }
            if sideB.kind.isEmpty { sideB = ComparisonChoice(kind: session.endpointKind, model: "") }
        }
        .onChange(of: session.reviewSelection) { _, ids in
            if ids.count == 1, let id = ids.first, images.contains(where: { $0.id == id }) {
                session.selectedImageID = id
            }
        }
    }

    // MARK: Filters

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                HStack(spacing: 0) {
                    ForEach(
                        ReviewFilter.allCases.filter { $0 != .notFinal || filter == .notFinal },
                        id: \.self
                    ) { item in
                        let count = media.count { item.matches(state(of: $0)) }
                        Button("\(item.title) \(count)") { filter = item }
                            .buttonStyle(InkSegmentStyle(selected: filter == item))
                            .accessibilityLabel("\(item.title), \(count) samples")
                    }
                }.padding(3).background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 9))
                Menu {
                    Button("Show not final") { filter = .notFinal }
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("More review filters")
            }
        }
    }

    // MARK: Contact sheet

    private func contactSheet(size: CGSize) -> some View {
        let width = size.width
        let gap: CGFloat = 14
        let leadWidth = min(348, max(250, width / 3))
        let editorHeight = min(118, max(80, size.height * 0.14))
        let besideWidth = width - leadWidth - gap
        let besideColumns = max(1, Int((besideWidth + gap) / (132 + gap)))
        let besideCard = (besideWidth - CGFloat(besideColumns - 1) * gap) / CGFloat(besideColumns)
        let selected = selection
        let leadImage = lead
        let others = selected.count > 1 ? shown : shown.filter { $0.id != leadImage?.id }
        return HStack(alignment: .top, spacing: gap) {
            Group {
                if selected.count > 1 {
                    batch(selected: selected)
                } else if let leadImage {
                    openPrint(leadImage, width: leadWidth, editorHeight: editorHeight)
                }
            }
            .frame(width: leadWidth)
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(besideCard), spacing: gap), count: besideColumns),
                alignment: .leading, spacing: 9
            ) {
                ForEach(others) { image in print(image, photoHeight: (besideCard - 12) * 0.70, selected: selected) }
            }
        }
    }

    private func print(_ image: ProjectImage, photoHeight: CGFloat, selected: Set<String>) -> some View {
        PrintCard(
            image: image, state: state(of: image), triggers: triggers, photoHeight: photoHeight,
            selected: selected.count > 1 && selected.contains(image.id)
        )
        .onTapGesture(count: 2) { openViewer(image) }
        .onTapGesture { choose(image) }
        .focusable()
        .onKeyPress(.space) { openViewer(image); return .handled }
        .onKeyPress(keys: Self.arrowKeys) { step($0, from: image) }
        .contextMenu {
            Button("View full size") { openViewer(image) }
            let excluded = state(of: image) == .excluded
            Button(excluded ? "Include in training" : "Exclude from training") {
                session.includeMedia(image.id, included: excluded)
            }
            if !excluded {
                Button("Compare captioning models…") { comparingImage = image }
            }
        }
        .accessibilityAddTraits(.isButton)
    }

    private func openViewer(_ image: ProjectImage) {
        openMediaViewer(.project(image.id), among: MediaViewerItem.projects(shown))
    }

    private func choose(_ image: ProjectImage, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        let current = ReviewSelection(selectedIDs: session.reviewSelection, anchorID: selectionAnchor)
        let updated = current.clicking(
            image.id,
            modifier: ReviewSelection.modifier(from: modifiers),
            in: shown.map(\.id),
            leadID: lead?.id
        )
        session.reviewSelection = updated.selectedIDs
        selectionAnchor = updated.anchorID
        if updated.selectedIDs == [image.id] { openedPreviewFocused = true }
        resultA = ""; resultB = ""
    }

    private static let arrowKeys: Set<KeyEquivalent> = [.leftArrow, .upArrow, .rightArrow, .downArrow]

    private func step(_ press: KeyPress, from image: ProjectImage) -> KeyPress.Result {
        guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]),
              let index = shown.firstIndex(where: { $0.id == image.id }) else { return .ignored }
        let next = index + ([.leftArrow, .upArrow].contains(press.key) ? -1 : 1)
        if shown.indices.contains(next) { choose(shown[next], modifiers: []) }
        return .handled
    }

    // MARK: The open print

    private func openPrint(_ image: ProjectImage, width: CGFloat, editorHeight: CGFloat) -> some View {
        let state = state(of: image)
        let excluded = state == .excluded
        return VStack(alignment: .leading, spacing: 0) {
            TrainingTargetPreview(url: image.url, fill: true)
                .frame(maxWidth: .infinity).frame(height: width * 0.69).clipped()
                .opacity(excluded ? 0.55 : 1)
                .overlay { if excluded { StrikeLine() } }
                .mediaViewerPreview(.project(image.id), among: MediaViewerItem.projects(shown))
                .focused($openedPreviewFocused)
                .onKeyPress(keys: Self.arrowKeys) { step($0, from: image) }
            HStack {
                Text(triggers.joined(separator: ", "))
                    .font(InstantPrint.display(size: 34))
                    .foregroundStyle(InstantPrint.ink)
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .padding(.top, 1).padding(.bottom, 1).padding(.horizontal, 2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                captionActions(image, excluded: excluded)
            }.padding(.vertical, 4)
            if case let .attention(note?) = state {
                Text(note).font(.system(size: 12.5)).foregroundStyle(InstantPrint.ink)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(InstantPrint.attention, in: RoundedRectangle(cornerRadius: 5))
                    .padding(.bottom, 6)
            }
            captionEditor(image, height: editorHeight, excluded: excluded)
            HStack(spacing: 9) {
                Button("Save caption") { save(image) }
                    .buttonStyle(PrintButtonStyle(kind: .secondary))
                    .disabled(session.editing || !session.hasUnsavedCaption(for: image))
                    .help("Save your edit (⌘S)")
                if excluded {
                    Button("Include") { session.includeMedia(image.id, included: true) }
                        .buttonStyle(PrintButtonStyle(kind: .primary))
                } else if image.isFinal, !session.hasUnsavedCaption(for: image) {
                    Button("Unmark final") { save(image, final: false) }
                        .buttonStyle(PrintButtonStyle(kind: .secondary))
                        .disabled(session.editing)
                } else {
                    Button("Mark final") { markFinal() }
                        .buttonStyle(PrintButtonStyle(kind: .primary))
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(session.editing || session.captionDraft(for: image).text.isBlank)
                        .help("Save this caption as final and move to the next non-final sample (⌘↩)")
                }
            }
            .padding(.top, 9)
        }
        .padding(8)
        .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(InstantPrint.developer, lineWidth: 2))
        .shadow(color: .black.opacity(0.10), radius: 4, x: 0, y: 2)
        .environment(\.colorScheme, .light)
        .contextMenu {
            Button("Compare captioning models…") { comparingImage = image }.disabled(excluded)
            Button("Discard edits") { session.discardCaptionDraft(for: image) }
                .disabled(!session.hasUnsavedCaption(for: image))
        }
    }

    private func captionEditor(_ image: ProjectImage, height: CGFloat, excluded: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: textBinding(for: image))
                .focused($editingCaption)
                .font(.system(size: 13)).foregroundStyle(InstantPrint.ink)
                .scrollContentBackground(.hidden)
                .padding(3)
            if !editingCaption {
                let text = session.captionDraft(for: image).text
                TriggerCaption(
                    text: text.isEmpty ? "Write a caption…" : text,
                    triggers: triggers,
                    size: 13,
                    lineLimit: 5
                )
                .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(InstantPrint.paper).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .frame(height: height)
        .background(InstantPrint.paper)
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(InstantPrint.rule, lineWidth: 1))
        .accessibilityLabel("Caption for \(image.id)")
        .disabled(session.editing || excluded)
    }

    private func captionActions(_ image: ProjectImage, excluded: Bool) -> some View {
        Menu {
            Button("Re-caption") { session.recaptionSample(image.id) }
                .disabled(session.busy || session.editing || excluded || !session.canRecaption(image))
            if session.canUndoRecaption(for: image.id) {
                Button("Undo re-caption") { session.undoRecaption(for: image.id) }
                    .disabled(session.busy || session.editing)
            }
            Button("Compare captioning models…") { comparingImage = image }.disabled(excluded)
            Button("Discard edits") { session.discardCaptionDraft(for: image) }
                .disabled(!session.hasUnsavedCaption(for: image))
        } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Caption actions")
    }

    // MARK: Several prints

    private func batch(selected: Set<String>) -> some View {
        let selectedImages = images.filter { selected.contains($0.id) }
        let eligible = Set(selectedImages.filter(session.canRecaption).map(\.id))
        let skippedCount = selectedImages.count - eligible.count
        return VStack(alignment: .leading, spacing: 12) {
            Text("\(selected.count) prints selected").font(.system(size: 20, weight: .semibold))
                .foregroundStyle(InstantPrint.ink)
            Text("Re-captioning replaces their model captions with new ones from your Captioning choices.")
                .font(.system(size: 13.5)).foregroundStyle(InstantPrint.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if skippedCount > 0 {
                Text("\(skippedCount) of them are skipped: final captions are protected, and prints with unsaved "
                    + "edits must be saved or discarded first.")
                    .font(.system(size: 13.5)).foregroundStyle(InstantPrint.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Re-caption \(eligible.count) prints") {
                session.caption(only: eligible, overwrite: true)
            }
            .buttonStyle(PrintButtonStyle(kind: .primary))
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(session.busy || eligible.isEmpty)
            .help("Re-caption the selected prints (⌘↩)")
            Text(session
                .demoMode ? "Prepared offline captions; no provider request." : "Uses your provider account credits.")
                .font(.system(size: 12.5)).foregroundStyle(InstantPrint.inkSecondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(InstantPrint.developer, lineWidth: 2))
        .environment(\.colorScheme, .light)
    }

    private var saveAction: CaptionSaveAction? {
        guard selection.count <= 1, let image = lead, state(of: image) != .excluded else { return nil }
        return CaptionSaveAction(
            save: { save(image) },
            disabled: session.editing || !session.hasUnsavedCaption(for: image)
        )
    }
}

extension ReviewView {
    private func save(_ image: ProjectImage, final: Bool? = nil) {
        let draft = session.captionDraft(for: image)
        session.saveCaption(id: image.id, text: draft.text, final: final ?? draft.isFinal)
    }

    private func markFinal() {
        guard !session.editing, selection.count <= 1, let image = lead,
              state(of: image) != .excluded, !image.isFinal || session.hasUnsavedCaption(for: image) else { return }
        // Snapshot before saving removes this sample from a filtered list.
        let order = shown.map(\.id)
        let previousSelection = session.reviewSelection
        let draft = session.captionDraft(for: image)
        guard !draft.text.isBlank else { return }
        session.saveCaption(id: image.id, text: draft.text, final: true)
        guard let saveTask = session.editTask else { return }
        Task {
            await saveTask.value
            guard session.errorMessage == nil,
                  session.project?.images.first(where: { $0.id == image.id })?.isFinal == true,
                  session.reviewSelection == previousSelection else { return }
            let finalIDs = Set((session.project?.images ?? []).filter {
                $0.isFinal && !session.hasUnsavedCaption(for: $0)
            }.map(\.id))
            let excludedIDs = Set((session.project?.excludedImages ?? []).map(\.id))
            if let next = ReviewSelection.nextNonFinal(
                after: image.id,
                order: order,
                finalIDs: finalIDs,
                excludedIDs: excludedIDs
            ) {
                session.reviewSelection = [next]
                selectionAnchor = next
                resultA = ""; resultB = ""
            }
        }
    }

    private func textBinding(for image: ProjectImage) -> Binding<String> {
        Binding(get: { session.captionDraft(for: image).text }, set: { text in
            var draft = session.captionDraft(for: image)
            draft.text = text
            session.setCaptionDraft(draft, for: image.id)
        })
    }

    // MARK: Comparison

    private func comparisonSheet(for image: ProjectImage) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Compare captioning models · \(image.id)").font(.title3.weight(.semibold))
            comparison(for: image)
            HStack {
                Spacer()
                Button("Done") { comparingImage = nil }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
            }
        }
        .padding(20).frame(minWidth: 620)
    }

    private func comparison(for image: ProjectImage) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Each model receives this exact image or clip and the same concept instructions. "
                + "The comparison does not replace the saved caption.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 20) {
                    choiceEditor("Model A", choice: $sideA).frame(minWidth: 260)
                    choiceEditor("Model B", choice: $sideB).frame(minWidth: 260)
                }
                VStack(alignment: .leading, spacing: 14) {
                    choiceEditor("Model A", choice: $sideA)
                    choiceEditor("Model B", choice: $sideB)
                }
            }
            HStack(spacing: 12) {
                Button(comparing ? "Comparing…" : "Compare models") { runComparison(id: image.id) }
                    .disabled(session.busy || comparing || sideA.model.isEmpty || sideB.model.isEmpty)
                Text(session
                    .demoMode ? "Prepared offline results; no provider requests." : "Uses credits from both accounts.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if !resultA.isEmpty || !resultB.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 20) {
                        result(sideA, text: resultA).frame(minWidth: 260)
                        result(sideB, text: resultB).frame(minWidth: 260)
                    }
                    VStack(alignment: .leading, spacing: 20) {
                        result(sideA, text: resultA)
                        result(sideB, text: resultB)
                    }
                }
            }
        }
    }

    private func choiceEditor(_ title: String, choice: Binding<ComparisonChoice>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Form {
                Picker("Account", selection: choice.kind) {
                    ForEach(ProviderChoices.kinds, id: \.self) { Text(session.accountTitle(forKind: $0)).tag($0) }
                }
                if choice.wrappedValue.kind == "openai", session.openAIUsesChatGPT, !session.demoMode {
                    ChatGPTModelPicker(title: "Model", model: choice.model, models: session.chatGPT.availableModels)
                } else {
                    TextField("Model", text: choice.model, prompt: Text("Model identifier"))
                }
            }.formStyle(.columns)
        }
        .onChange(of: choice.wrappedValue.kind) { _, new in
            guard !(new == "openai" && session.openAIUsesChatGPT) else { return }
            choice.wrappedValue.model = session.defaultModel(for: new)
        }
    }

    private func result(_ choice: ComparisonChoice, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(session.accountTitle(forKind: choice.kind)) · \(choice.model)").font(.headline).lineLimit(2)
            Text(text.isEmpty ? "Waiting…" : text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(text.isEmpty ? StudioStyle.supportingText : .primary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func runComparison(id: String) {
        resultA = ""; resultB = ""
        comparing = true
        let sides = [sideA, sideB]
        Task {
            defer { comparing = false }
            for (index, side) in sides.enumerated() {
                session.comparison = ""
                session.compare(id: id, model: side.model, kind: side.kind)
                await session.task?.value
                guard comparingImage?.id == id, session.errorMessage == nil, !session.comparison.isEmpty else { return }
                if index == 0 { resultA = session.comparison } else { resultB = session.comparison }
            }
            session.message = "Comparison ready. Your saved caption is unchanged."
        }
    }
}
