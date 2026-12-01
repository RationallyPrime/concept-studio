import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

struct ConceptsView: View {
    @Bindable var session: StudioSession
    @State private var editor: EditorSelection?
    @State private var referenceAssetSelection: ReferenceSelection?
    @State private var multipleConcepts = false
    @State private var targetedReferenceTrigger: String?

    private var concepts: [Concept] {
        session.project?.job.concepts ?? []
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: StudioStyle.contentSpacing) {
                Text("Choose the concept this LoRA will learn")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("A concept can be a person, an object, a character, a visual style or a movement. "
                    + "Start with one concept. The captions describe everything else in your training data, "
                    + "while a trigger names the concept itself.")
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Adult content", isOn: Binding(
                    get: { session.project?.job.adultContent ?? false },
                    set: { session.setAdultContent($0) }
                ))
                .disabled(session.busy || session.editing)
                Text(
                    "Describe dress or undress explicitly. "
                        + "Adult projects also describe sexual activity and keep publishing private."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                if concepts.isEmpty {
                    Text(
                        "This project is ready for its first concept. "
                            + "Add one before continuing to captioning or training."
                    )
                    .foregroundStyle(StudioStyle.supportingText).fixedSize(horizontal: false, vertical: true)
                    Button("Add the first concept…", systemImage: "plus") {
                        editor = EditorSelection(existing: nil)
                    }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(session.busy || session.editing)
                }
                if session.demoMode {
                    StudioNotice("The demo starts with the facial identity of one fictional adult. "
                        + "Its original trigger is NORA7. The 24 synthetic photos vary the clothes, "
                        + "pose, setting and light.")
                }
                ForEach(concepts, id: \.trigger) { concept in
                    conceptSummary(concept)
                }
                if !session.advancedUser, !session.advancedConceptOverrides.isEmpty {
                    StudioNotice("Advanced settings still in force: "
                        + session.advancedConceptOverrides.joined(separator: "; ")
                        + ". Turn on Advanced user to edit them.")
                }
                if session.advancedUser {
                    DisclosureGroup("Advanced settings") {
                        VStack(alignment: .leading, spacing: 14) {
                            Toggle("Configure multiple concepts in one LoRA", isOn: $multipleConcepts)
                                .disabled(concepts.count > 1)
                            Text(
                                "Each concept needs its own trigger. Confirm locations for people, objects "
                                    + "and characters; "
                                    + "style and motion apply to the whole target automatically. "
                                    + "Use this only when you intend to train the concepts together."
                            )
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                            if multipleConcepts || concepts.count > 1 {
                                Button("Add concept…", systemImage: "plus") { editor = EditorSelection(existing: nil) }
                                    .disabled(session.busy || session.editing)
                            }
                        }.padding(.top, 10)
                    }
                }
            }.frame(maxWidth: 1000, alignment: .leading)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Button(concepts.count == 1 ? "Confirm concept and continue" : "Confirm concepts and continue") {
                    session.confirmConcepts()
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Save these concepts and open \(session.nextStep?.title ?? "the next step") (⌘↩)")
                .disabled(session.project == nil || concepts.isEmpty || session.busy || session.editing)
            }.padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.ground)
        }
        .sheet(item: $editor) { ConceptEditor(session: session, existing: $0.existing) }
        .sheet(item: $referenceAssetSelection) { ReferenceAssetSheet(session: session, concept: $0.concept) }
        .onAppear { multipleConcepts = concepts.count > 1; session.inspectReferenceFaces() }
    }

    private struct EditorSelection: Identifiable {
        let id = UUID()
        let existing: Concept?
    }

    private struct ReferenceSelection: Identifiable {
        let id = UUID()
        let concept: Concept
    }

    private func conceptSummary(_ concept: Concept) -> some View {
        HStack(alignment: .top, spacing: 22) {
            conceptPrint(concept).frame(width: 300)
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 0) {
                        boundaryColumn("\(concept.trigger) holds", concept.traitsToLearn)
                        Rectangle().fill(InstantPrint.rule).frame(width: 1).padding(.horizontal, 18)
                        boundaryColumn(
                            "Captions describe",
                            session.project?.job.captionConcept(concept).attributesToDescribe ?? concept
                                .attributesToDescribe
                        )
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if !concept.explicitBoundaryDecisions.isEmpty {
                        Divider()
                        ForEach(Array(concept.explicitBoundaryDecisions), id: \.key) { detail, decision in
                            Text("\(detail): \(decision)").font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Divider()
                    Text(concept.targetConcept.captionExplanation)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button("Edit concept…", systemImage: "pencil") { editor = EditorSelection(existing: concept) }
                        .disabled(session.busy || session.editing)
                    if concept.targetConcept.requiresLocator {
                        Button(concept.targetConcept
                            .isPersonIdentity ? "Choose reference photo…" : "Choose reference image…") {
                                if let url = ProjectAccess.chooseImages(multiple: false).first {
                                    session.chooseReference(trigger: concept.trigger, from: url)
                                }
                            }.disabled(session.busy || session.editing)
                    }
                }
                HStack(spacing: 10) {
                    let refConfig = session.projectState.referenceConfig(for: concept)
                    let built = session.projectState.latestBuiltReferenceAsset(forTrigger: concept.trigger)
                    Button("Reference asset…", systemImage: "square.stack.3d.up") {
                        referenceAssetSelection = ReferenceSelection(concept: concept)
                    }
                    .disabled(session.busy || session.editing)
                    PrintStateChip(state: .other(refConfig.role.displayName))
                    if let built {
                        PrintStateChip(state: .other("Built · \(built.totalRefPackTokens) tok"))
                    }
                }
                if let warnings = session.faceReferenceWarnings[concept.trigger], !warnings.isEmpty {
                    StudioNotice(warnings.joined(separator: " "), symbol: "exclamationmark.triangle")
                }
                if concept.targetConcept.requiresLocator {
                    Text(concept.targetConcept.isPersonIdentity
                        ? "Use a clear reference to help identify the same person in each sample."
                        : "A reference helps the model locate this object or character in each sample.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            }
        }
    }

    private func canDropReference(for concept: Concept) -> Bool {
        concept.targetConcept.requiresLocator && !session.busy && !session.editing
    }

    static func firstDroppedImageURL(in urls: [URL]) -> URL? {
        urls.first { url in
            guard url.isFileURL else { return false }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard !isDirectory, let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return type.conforms(to: .image)
        }
    }

    private func conceptPrint(_ concept: Concept) -> some View {
        let card = VStack(alignment: .leading, spacing: 0) {
            Group {
                if concept.targetConcept.requiresLocator, let reference = session.references[concept.trigger] {
                    TrainingTargetPreview(url: reference, fill: true).id(session.referenceRevision)
                        .accessibilityLabel("Reference for \(concept.trigger)")
                } else {
                    ZStack {
                        InstantPrint.filterTrack
                        Image(systemName: concept.targetConcept.requiresLocator ? "person.crop.square" : "sparkles")
                            .font(.system(size: 44, weight: .light)).foregroundStyle(InstantPrint.inkSecondary)
                    }
                    .accessibilityLabel(concept.targetConcept.requiresLocator ? "No reference chosen" : "")
                }
            }
            .frame(maxWidth: .infinity).frame(height: 300).clipped()
            VStack(alignment: .leading, spacing: 4) {
                Text(concept.trigger).font(InstantPrint.display(size: 38)).tracking(2.5)
                    .foregroundStyle(InstantPrint.ink).lineLimit(1).minimumScaleFactor(0.5)
                    .textSelection(.enabled)
                Text(concept.classNoun.caseInsensitiveCompare(concept.targetConcept.title) == .orderedSame
                    ? concept.targetConcept.title
                    : "\(concept.targetConcept.title) · class noun \(concept.classNoun)")
                    .font(.system(size: 13.5)).foregroundStyle(InstantPrint.inkSecondary)
            }
            .padding(.horizontal, 6).padding(.top, 10).padding(.bottom, 14)
        }
        .padding([.horizontal, .top], 8)
        .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
        .overlay {
            if targetedReferenceTrigger == concept.trigger, canDropReference(for: concept) {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(InstantPrint.developer, lineWidth: 2.5)
                    .padding(-3)
                    .allowsHitTesting(false)
            }
        }
        .environment(\.colorScheme, .light)

        return Group {
            if concept.targetConcept.requiresLocator {
                card
                    .help("Drop an image here to set the reference for \(concept.trigger).")
                    .dropDestination(for: URL.self) { urls, _ in
                        guard canDropReference(for: concept),
                              let url = Self.firstDroppedImageURL(in: urls) else { return false }
                        session.chooseReference(trigger: concept.trigger, from: url)
                        return true
                    } isTargeted: { targeted in
                        if targeted, canDropReference(for: concept) {
                            targetedReferenceTrigger = concept.trigger
                        } else if targetedReferenceTrigger == concept.trigger {
                            targetedReferenceTrigger = nil
                        }
                    }
            } else {
                card
            }
        }
    }

    private func boundaryColumn(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { line in
                Text(line).font(.system(size: 14))
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ConceptEditorFields: Equatable {
    var trigger: String
    var classNoun: String
    var target: TargetConcept
    var intent: String
    var describe: String
    var decisions: [BoundaryDecision]

    init(existing: Concept?, newTrigger: String) {
        target = existing?.targetConcept ?? .facialIdentity
        trigger = existing?.trigger ?? newTrigger
        classNoun = existing?.classNoun ?? target.defaultClassNoun
        intent = existing?.traitsToLearn.joined(separator: "; ") ?? ""
        describe = (existing?.attributesToDescribe ?? target.defaultDescribedAttributes).joined(separator: "\n")
        decisions = existing?.explicitBoundaryDecisions.map { BoundaryDecision(detail: $0.key, decision: $0.value) }
            ?? []
    }

    mutating func apply(_ draft: BoundaryDraft, requestedFor original: Self) -> Bool {
        guard self == original else { return false }
        let learned = Self.cleanLines(draft.learn)
        let described = Self.cleanLines(draft.describe)
        if !learned.isEmpty { intent = learned.joined(separator: "; ") }
        if !described.isEmpty { describe = described.joined(separator: "\n") }
        decisions = draft.decisions.compactMap { entry in
            let detail = entry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let decision = Self.singleLine(entry.decision)
            guard !detail.isEmpty, !decision.isEmpty else { return nil }
            return BoundaryDecision(detail: detail, decision: decision)
        }
        return true
    }

    func concept() throws -> Concept {
        var exceptions = OrderedDictionary<String, String>()
        for entry in decisions {
            if entry.detail.isBlank, entry.decision.isBlank { continue }
            guard !entry.detail.isBlank, !entry.decision.isBlank else {
                throw StudioError.message("Enter a detail and a decision for each boundary exception.")
            }
            guard exceptions[entry.detail] == nil else {
                throw StudioError.message("The detail ‘\(entry.detail)’ has two boundary exceptions. Combine them.")
            }
            exceptions[entry.detail] = entry.decision
        }
        return try Concept(
            trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines),
            classNoun: classNoun.trimmingCharacters(in: .whitespacesAndNewlines), targetConcept: target,
            traitsToLearn: [intent.trimmingCharacters(in: .whitespacesAndNewlines)],
            attributesToDescribe: describe.split(separator: "\n").map(String.init),
            explicitBoundaryDecisions: exceptions
        )
    }

    private static func cleanLines(_ values: [String]) -> [String] {
        values.map(singleLine).filter { !$0.isEmpty }
    }

    private static func singleLine(_ value: String) -> String {
        value
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

struct ConceptEditor: View {
    @Bindable var session: StudioSession
    let existing: Concept?
    @Environment(\.dismiss) private var dismiss
    @State private var fields: ConceptEditorFields
    @State private var drafting = false
    @State private var draftReady = false
    @State private var error = ""

    init(session: StudioSession, existing: Concept?) {
        self.session = session
        self.existing = existing
        _fields = State(initialValue: ConceptEditorFields(
            existing: existing, newTrigger: "CONCEPT\((session.project?.job.concepts.count ?? 0) + 1)"
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(existing == nil ? "Add concept" : "Edit concept")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            StudioTermsHelp(terms: [.concept, .conceptBoundary, .trigger, .classNoun] + choices.map(\.term))
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Picker("Concept category", selection: $fields.target) {
                        ForEach(choices, id: \.self) { Text($0.title).tag($0) }
                    }
                    StudioSection(
                        title: fields.target.question,
                        subtitle: "Describe the one concept your training examples share."
                    ) {
                        TextField(fields.target.example, text: $fields.intent, axis: .vertical).lineLimit(2 ... 4)
                            .accessibilityLabel(fields.target.question)
                        boundaryDraftControls
                        Text(fields.target.captionExplanation).font(.callout)
                            .foregroundStyle(StudioStyle.supportingText)
                    }
                    StudioSection(title: "Trigger", subtitle: "An uncommon name for the concept, such as NORA7.") {
                        TextField("Trigger", text: $fields.trigger)
                        Text(
                            "Captions include this exact name. Use it in generation prompts to request the concept."
                        )
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                    if !session.advancedUser {
                        let overrides = (fields.classNoun != fields.target.defaultClassNoun
                            ? ["Class noun: \(fields.classNoun)"] : [])
                            + (fields.describe != fields.target.defaultDescribedAttributes.joined(separator: "\n")
                                ? ["Caption details: \(fields.describe)"] : [])
                            + fields.decisions.map { "\($0.detail): \($0.decision)" }
                            + (!TargetConcept.beginnerChoices.contains(fields.target)
                                ? ["Detailed category: \(fields.target.title)"] : [])
                        if !overrides.isEmpty {
                            StudioNotice("Advanced settings still in force: " + overrides.joined(separator: "; ")
                                + ". Turn on Advanced user to edit them.")
                        }
                    }
                    if session.advancedUser {
                        DisclosureGroup("Advanced settings") {
                            VStack(alignment: .leading, spacing: 14) {
                                TextField("Class noun", text: $fields.classNoun)
                                Text("The ordinary noun used beside the trigger: person, dog, mug, style or motion.")
                                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                                Text("Caption detail overrides").font(.headline)
                                Text("The category supplies these defaults. Change them only to refine which details "
                                    + "the captions should describe; use one per line.").font(.callout)
                                TextEditor(text: $fields.describe).frame(height: 100).border(.quaternary)
                                    .accessibilityLabel("Caption detail overrides")
                                boundaryExceptions
                                Picker("Detailed category", selection: $fields.target) {
                                    ForEach(TargetConcept.allCases, id: \.self) { Text($0.title).tag($0) }
                                }
                            }.padding(.top, 10)
                        }
                    }
                }.padding(.trailing, 8)
            }
            if !error.isEmpty { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save concept") { save() }.buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .keyboardShortcut(.defaultAction)
                    .disabled(fields.intent.isBlank || fields.trigger.isBlank || drafting)
            }
        }.padding(28).frame(width: 660, height: 650).tint(StudioStyle.accent)
            .onChange(of: fields.target) { old, new in
                guard old != new else { return }
                if fields.classNoun == old.defaultClassNoun { fields.classNoun = new.defaultClassNoun }
                if fields.intent == old.defaultLearningTarget { fields.intent = new.defaultLearningTarget }
                fields.describe = new.defaultDescribedAttributes.joined(separator: "\n")
            }
            .onChange(of: session.busy) { _, busy in
                if !busy { drafting = false }
            }
    }

    @ViewBuilder private var boundaryExceptions: some View {
        Text("Boundary exceptions").font(.headline)
        Text("For each detail, describe whether it belongs to the concept or should vary in captions.")
            .font(.callout)
        ForEach($fields.decisions) { $entry in
            HStack(alignment: .top) {
                TextField("Detail", text: $entry.detail, axis: .vertical)
                TextField("Decision", text: $entry.decision, axis: .vertical)
                Button("Remove exception", systemImage: "minus.circle") {
                    let id = entry.id
                    fields.decisions.removeAll { $0.id == id }
                }.labelStyle(.iconOnly)
            }
        }
        Button("Add exception", systemImage: "plus") {
            fields.decisions.append(BoundaryDecision(detail: "", decision: ""))
        }
    }

    @ViewBuilder private var boundaryDraftControls: some View {
        HStack(spacing: 10) {
            Button("Draft boundary with AI", systemImage: "sparkles") { draftBoundary() }
                .disabled(fields.intent.isBlank || session.busy)
            if drafting {
                ProgressView().controlSize(.small)
            }
        }
        Text(session.demoMode ? "Prepared demo draft; no model called." : session.assistantProviderNotice)
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        if draftReady {
            StudioNotice(
                "Draft applied. Review what the trigger holds"
                    + (session.advancedUser ? " and the advanced boundary fields below" : "")
                    + ", then choose Save concept to confirm.",
                symbol: "sparkles"
            )
        }
    }

    private var choices: [TargetConcept] {
        TargetConcept.beginnerChoices.contains(fields.target)
            ? TargetConcept.beginnerChoices : TargetConcept.beginnerChoices + [fields.target]
    }

    private func draftBoundary() {
        let original = fields
        let description = original.intent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else { return }
        error = ""
        draftReady = false
        drafting = true
        session.draftBoundary(description: description) { draft in
            drafting = false
            draftReady = fields.apply(draft, requestedFor: original)
            if !draftReady { error = "The concept changed while drafting. Draft again to use your latest edits." }
            return draftReady
        } onFailure: { message in
            drafting = false
            error = message
        }
    }

    private func save() {
        do {
            try session.saveConcept(fields.concept(), replacing: existing?.trigger)
            dismiss()
        } catch { self.error = StudioSession.describe(error) }
    }
}
