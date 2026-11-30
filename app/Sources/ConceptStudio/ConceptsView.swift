import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

struct ConceptsView: View {
    @Bindable var session: StudioSession
    @State private var editor: EditorSelection?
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
        .onAppear { multipleConcepts = concepts.count > 1; session.inspectReferenceFaces() }
    }

    private struct EditorSelection: Identifiable {
        let id = UUID()
        let existing: Concept?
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
            guard !isDirectory else { return false }
            guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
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

struct BoundaryPrefill: Equatable, Sendable {
    let intent: String
    let describe: String
    let decisions: String

    init(_ draft: BoundaryDraft) {
        intent = Self.cleanLines(draft.learn).joined(separator: "; ")
        describe = Self.cleanLines(draft.describe).joined(separator: "\n")
        decisions = draft.decisions.compactMap { entry in
            let detail = Self.singleLine(entry.detail)
            let decision = Self.singleLine(entry.decision)
            guard !detail.isEmpty, !decision.isEmpty else { return nil }
            return "\(detail): \(decision)"
        }.joined(separator: "\n")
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
    @State private var trigger = ""
    @State private var classNoun = "person"
    @State private var target = TargetConcept.facialIdentity
    @State private var intent = ""
    @State private var describe = ""
    @State private var decisions = ""
    @State private var drafting = false
    @State private var draftReady = false
    @State private var error = ""

    init(session: StudioSession, existing: Concept?) {
        self.session = session
        self.existing = existing
        let category = existing?.targetConcept ?? .facialIdentity
        _trigger = State(initialValue: existing?.trigger ?? "CONCEPT\((session.project?.job.concepts.count ?? 0) + 1)")
        _classNoun = State(initialValue: existing?.classNoun ?? category.defaultClassNoun)
        _target = State(initialValue: category)
        _intent = State(initialValue: existing?.traitsToLearn.joined(separator: "; ") ?? "")
        _describe = State(initialValue: (existing?.attributesToDescribe ?? category.defaultDescribedAttributes)
            .joined(separator: "\n"))
        _decisions = State(initialValue: existing?.explicitBoundaryDecisions
            .map { "\($0.key): \($0.value)" }.joined(separator: "\n") ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(existing == nil ? "Add concept" : "Edit concept")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            StudioTermsHelp(terms: [.concept, .conceptBoundary, .trigger, .classNoun] + choices.map(\.term))
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    Picker("Concept category", selection: $target) {
                        ForEach(choices, id: \.self) { Text($0.title).tag($0) }
                    }
                    StudioSection(
                        title: target.question,
                        subtitle: "Describe the one concept your training examples share."
                    ) {
                        TextField(target.example, text: $intent, axis: .vertical).lineLimit(2 ... 4)
                            .accessibilityLabel(target.question)
                        boundaryDraftControls
                        Text(target.captionExplanation).font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                    StudioSection(title: "Trigger", subtitle: "An uncommon name for the concept, such as NORA7.") {
                        TextField("Trigger", text: $trigger)
                        Text(
                            "Captions include this exact name. Use it in generation prompts to request the concept."
                        )
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    }
                    if !session.advancedUser {
                        let overrides = (classNoun != target.defaultClassNoun ? ["Class noun: \(classNoun)"] : [])
                            + (describe != target.defaultDescribedAttributes.joined(separator: "\n")
                                ? ["Caption details: \(describe)"] : [])
                            + (!decisions.isEmpty ? ["Boundary exceptions: \(decisions)"] : [])
                            +
                            (!TargetConcept.beginnerChoices
                                .contains(target) ? ["Detailed category: \(target.title)"] : [])
                        if !overrides.isEmpty {
                            StudioNotice("Advanced settings still in force: " + overrides.joined(separator: "; ")
                                + ". Turn on Advanced user to edit them.")
                        }
                    }
                    if session.advancedUser {
                        DisclosureGroup("Advanced settings") {
                            VStack(alignment: .leading, spacing: 14) {
                                TextField("Class noun", text: $classNoun)
                                Text("The ordinary noun used beside the trigger: person, dog, mug, style or motion.")
                                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                                Text("Caption detail overrides").font(.headline)
                                Text("The category supplies these defaults. Change them only to refine which details "
                                    + "the captions should describe; use one per line.").font(.callout)
                                TextEditor(text: $describe).frame(height: 100).border(.quaternary)
                                    .accessibilityLabel("Caption detail overrides")
                                Text("Boundary exceptions").font(.headline)
                                Text("Optional: detail: decision, one per line. For example, explain whether a "
                                    + "character's permanent costume belongs to the concept.").font(.callout)
                                TextEditor(text: $decisions).frame(height: 75).border(.quaternary)
                                    .accessibilityLabel("Boundary exceptions")
                                Picker("Detailed category", selection: $target) {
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
                    .disabled(intent.isBlank || trigger.isBlank || drafting)
            }
        }.padding(28).frame(width: 660, height: 650).tint(StudioStyle.accent)
            .onChange(of: target) { old, new in
                guard old != new else { return }
                if classNoun == old.defaultClassNoun { classNoun = new.defaultClassNoun }
                if intent == old.defaultLearningTarget { intent = new.defaultLearningTarget }
                describe = new.defaultDescribedAttributes.joined(separator: "\n")
            }
            .onChange(of: session.busy) { _, busy in
                if !busy { drafting = false }
            }
    }

    @ViewBuilder private var boundaryDraftControls: some View {
        HStack(spacing: 10) {
            Button("Draft boundary with AI", systemImage: "sparkles") { draftBoundary() }
                .disabled(intent.isBlank || session.busy)
            if drafting {
                ProgressView().controlSize(.small)
            }
        }
        Text(session.demoMode
            ? "Prepared demo draft; no model called."
            : "Uses your selected captioning provider and may use account credits. "
            + "Set up a gateway key in Settings first.")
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
        TargetConcept.beginnerChoices.contains(target)
            ? TargetConcept.beginnerChoices : TargetConcept.beginnerChoices + [target]
    }

    private func draftBoundary() {
        let description = intent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else { return }
        error = ""
        draftReady = false
        drafting = true
        session.draftBoundary(description: description) { draft in
            let prefill = BoundaryPrefill(draft)
            if !prefill.intent.isEmpty { intent = prefill.intent }
            if !prefill.describe.isEmpty { describe = prefill.describe }
            decisions = prefill.decisions
            drafting = false
            draftReady = true
        } onFailure: { message in
            drafting = false
            error = message
        }
    }

    private func save() {
        do {
            let pairs = try decisions.split(separator: "\n").map { line -> (String, String) in
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2
                else { throw StudioError.message("Use detail: decision for each boundary exception.") }
                return (parts[0].trimmingCharacters(in: .whitespaces), parts[1].trimmingCharacters(in: .whitespaces))
            }
            let concept = try Concept(
                trigger: trigger.trimmingCharacters(in: .whitespacesAndNewlines),
                classNoun: classNoun.trimmingCharacters(in: .whitespacesAndNewlines), targetConcept: target,
                traitsToLearn: [intent.trimmingCharacters(in: .whitespacesAndNewlines)],
                attributesToDescribe: describe.split(separator: "\n").map(String.init),
                explicitBoundaryDecisions: OrderedDictionary(pairs)
            )
            try session.saveConcept(concept, replacing: existing?.trigger)
            dismiss()
        } catch { self.error = StudioSession.describe(error) }
    }
}
