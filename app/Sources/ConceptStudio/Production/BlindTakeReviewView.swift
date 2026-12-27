import PrevisCore
import SwiftUI

/// Blind A/B comparison of two saved movie takes of one shot.
/// Reuses `TakeReviewClock`, `TakeReviewPicture`, `TakeReviewTransport`, `TakeReviewMarks`
/// and `TakeSettingsDetails` without modifying chosen takes, verdicts or original media.
struct BlindTakeReviewView: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    let initialPair: (UUID, UUID)
    var initialReviewID: UUID?
    var swappedForNewReview: Bool?
    var readOnly = false
    let onClose: () -> Void

    @State private var clock: TakeReviewClock
    @State private var reviews: [BlindTakeReview] = []
    @State private var activeReviewID: UUID?
    @State private var chosenTakeID: UUID?
    @State private var usability: BlindTakeReview.Usability?
    @State private var preference: BlindTakeReview.Preference?
    @State private var criteria: [BlindTakeReview.Criterion: BlindTakeReview.CriterionJudgment] = [:]
    @State private var notes = ""
    @State private var revealed: BlindTakeReview.RevealedComparison?
    @State private var inspectingSettings: TakeRecord?
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    init(
        session: StudioSession, project: ProductionProject, scene: PrevisScene, shot: Shot,
        takes: [TakeRecord], initialPair: (UUID, UUID), initialReviewID: UUID? = nil,
        swappedForNewReview: Bool? = nil, readOnly: Bool = false,
        clock: TakeReviewClock = TakeReviewClock(), onClose: @escaping () -> Void
    ) {
        self.session = session; self.project = project; self.scene = scene; self.shot = shot
        self.takes = takes; self.initialPair = initialPair; self.initialReviewID = initialReviewID
        self.swappedForNewReview = swappedForNewReview; self.readOnly = readOnly; self.onClose = onClose
        _clock = State(initialValue: clock)
    }

    var body: some View {
        @Bindable var clock = clock
        return VStack(alignment: .leading, spacing: 0) {
            headerStrip
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                toolbar
                if let errorMessage { StudioNotice(errorMessage, symbol: "exclamationmark.triangle") }
                if let statusMessage {
                    Text(statusMessage).font(.caption).foregroundStyle(InstantPrint.frameMuted)
                }
                videoStrip
                TakeReviewTransport(
                    clock: clock, cues: [], title: { activePresentation?.label(for: $0) ?? "Clip" },
                    comparesRehearsal: false, sent: nil, showsReplay: true, showsCuesAndMarks: false
                )
                TakeReviewMarks(clock: clock)
                Divider()
                ScrollView {
                    bottomPanels.padding(.bottom, 10).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 26).padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(InstantPrint.frameText)
        .background(InstantPrint.frame)
        .environment(\.colorScheme, .dark)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, "i", "o", "r"]) { handleKey($0.key) }
        .onAppear { loadOrCreate(); focused = true }
        .onDisappear { clock.pause() }
        .popover(item: $inspectingSettings) { take in
            ScrollView {
                TakeSettingsDetails(
                    take: take, projectDirectory: project.directory, advanced: session.advancedUser
                ).padding(18)
            }
            .frame(width: 460, height: 380)
        }
    }

    private var activeReview: BlindTakeReview? {
        reviews.first { $0.id == activeReviewID }
    }

    private var activePresentation: BlindTakeReview.BlindPresentation? {
        activeReview?.presentation()
    }

    private var allCriteriaRated: Bool {
        BlindTakeReview.Criterion.allCases.allSatisfy { criteria[$0] != nil }
    }

    private var canSaveVerdict: Bool {
        guard let review = activeReview, !review.isRevealed, !readOnly else { return false }
        return usability != nil && preference != nil && allCriteriaRated
    }

    private var canReveal: Bool {
        guard let review = activeReview, !review.isRevealed, !readOnly else { return false }
        return review.verdict != nil
    }

    private var bothSilent: Bool {
        !clock.reels.isEmpty && clock.reels.allSatisfy { $0.audioTracks == 0 }
    }

    private var headerStrip: some View {
        HStack {
            Text("ConceptStudio").fontWeight(.bold)
            Spacer()
            Text("\(project.name) › \(scene.name) › \(shot.name)").foregroundStyle(InstantPrint.frameMuted)
        }
        .font(.subheadline).padding(.leading, 78).padding(.trailing, 24).frame(height: 38)
    }

    private var toolbar: some View {
        @Bindable var clock = clock
        return HStack(spacing: 12) {
            Button {
                clock.pause()
                onClose()
            } label: {
                Label("Take review", systemImage: "arrow.left")
            }
            .buttonStyle(.plain).help("Return to Take review").keyboardShortcut(.cancelAction)
            Divider().frame(height: 20)
            Text("Blind A/B").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if reviews.count > 1 {
                Picker("Saved review", selection: $activeReviewID) {
                    ForEach(Array(reviews.enumerated()), id: \.element.id) { index, item in
                        Text(reviewMenuTitle(item, number: index + 1)).tag(Optional(item.id))
                    }
                }
                .labelsHidden().fixedSize()
                .onChange(of: activeReviewID) { selectActiveReview() }
            }
            Spacer()
            Picker("Compare mode", selection: $clock.mode) {
                ForEach(TakeReviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .disabled(clock.reels.count < 2)
            if clock.mode == .flip {
                Button("Flip A/B") { flipAndSyncAudio() }
            } else if clock.mode == .one, let presentation = activePresentation {
                Picker("View", selection: Binding(
                    get: { clock.selected },
                    set: { selectSingleClip($0) }
                )) {
                    ForEach(presentation.slots) { slot in
                        Text(slot.label).tag(Optional(slot.reelID))
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
        }
    }

    private var videoStrip: some View {
        HStack(spacing: 18) {
            ForEach(clock.displayedReels, id: \.id) { reel in
                blindPrintView(reel)
            }
        }
        .fixedSize(horizontal: false, vertical: clock.displayedReels.count == 2)
    }

    private func blindPrintView(_ reel: TakeReviewClock.Reel) -> some View {
        let slot = activePresentation?.slot(for: reel.id)
        let label = slot?.label ?? "Clip"
        let revealedSummary = slot.flatMap { revealed?.summary(for: $0) }
        let isAudible = clock.audible?.reel == reel.id
        return VStack(alignment: .leading, spacing: 0) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.black)
                .overlay {
                    if reel.timing.sourceTime(at: clock.frame) == nil {
                        Text("Outside this clip").foregroundStyle(.white)
                            .accessibilityAddTraits(.isStaticText)
                    } else {
                        TakeReviewPicture(player: reel.player).allowsHitTesting(false)
                            .accessibilityLabel("\(label), shot frame \(clock.frame)")
                    }
                }
            HStack(spacing: 8) {
                Text(label).bold()
                if let revealedSummary {
                    Text("· \(revealedSummary.takeTitle)").lineLimit(1)
                    if revealedSummary.isChosen { TakeChosenMark() }
                }
                Spacer(minLength: 4)
                if reel.audioTracks == 0 {
                    Text("No sound").font(.caption).foregroundStyle(InstantPrint.inkSecondary)
                } else if isAudible {
                    Label("Listening", systemImage: "speaker.wave.2.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(InstantPrint.developerButton)
                } else {
                    Button("Listen") { listen(to: reel) }
                        .buttonStyle(.plain)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(InstantPrint.ink)
                        .underline()
                        .accessibilityLabel("Listen to \(label)")
                        .help("Play sound from \(label) only")
                }
            }
            .foregroundStyle(InstantPrint.ink).font(.subheadline)
            .padding(.horizontal, 4).padding(.vertical, 8)
        }
        .padding([.horizontal, .top], 7).background(InstantPrint.paper)
        .overlay {
            if clock.selected == reel.id {
                Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectClip(reel)
            focused = true
        }
        .accessibilityAddTraits(clock.selected == reel.id ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { selectClip(reel) }
    }

    private var bottomPanels: some View {
        HStack(alignment: .top, spacing: 24) {
            verdictSection
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            revealSection
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private extension BlindTakeReviewView {
    var verdictSection: some View {
        let locked = activeReview?.isRevealed == true || readOnly
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Blind verdict").font(.headline)
                if activeReview?.isRevealed == true {
                    Text("· Locked").font(.subheadline).foregroundStyle(InstantPrint.frameMuted)
                }
            }
            if readOnly {
                Text("This scene is read-only. You can still compare clips, but verdicts cannot be saved.")
                    .font(.caption).foregroundStyle(InstantPrint.frameMuted)
            }
            choiceRow("Usable") {
                ForEach(BlindTakeReview.Usability.allCases, id: \.self) { option in
                    optionButton(
                        option.rawValue,
                        accessibilityLabel: "Usable: \(option.rawValue)",
                        selected: usability == option,
                        disabled: locked
                    ) {
                        usability = option
                    }
                }
            }
            choiceRow("Preferred") {
                ForEach(BlindTakeReview.Preference.allCases, id: \.self) { option in
                    optionButton(
                        option.rawValue,
                        accessibilityLabel: "Preferred: \(option.rawValue)",
                        selected: preference == option,
                        disabled: locked
                    ) {
                        preference = option
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Separate checks").font(.subheadline.weight(.semibold))
                    if bothSilent {
                        Text("Both clips are silent — choose N/A for Sound.")
                            .font(.caption).foregroundStyle(InstantPrint.frameMuted)
                    }
                }
                ForEach(BlindTakeReview.Criterion.allCases, id: \.self) { criterion in
                    choiceRow(criterion.title) {
                        ForEach(BlindTakeReview.CriterionJudgment.allCases, id: \.self) { choice in
                            optionButton(
                                choice.rawValue,
                                accessibilityLabel: "\(criterion.title): \(choice.rawValue)",
                                selected: criteria[criterion] == choice,
                                disabled: locked
                            ) {
                                criteria[criterion] = choice
                            }
                        }
                    }
                }
            }
            TextField(
                "Notes",
                text: $notes,
                prompt: Text("Notes (optional): what stood out in picture, motion, identity or sound"),
                axis: .vertical
            )
            .lineLimit(1 ... 3)
            .textFieldStyle(.roundedBorder)
            .disabled(locked)
            verdictButtons
        }
    }

    var verdictButtons: some View {
        HStack(spacing: 10) {
            Button("Save verdict") { saveVerdict() }
                .buttonStyle(PrintButtonStyle(kind: .primary))
                .disabled(!canSaveVerdict)
            Button("Reveal settings & costs") { revealDetails() }
                .disabled(!canReveal)
                .help("Available after you save your blind verdict")
            if activeReview?.isRevealed == true, !readOnly {
                Button("New blind round") { startFreshRound() }
                    .help("Start a new randomized blind review of these two takes without erasing this one")
            }
        }
    }

    @ViewBuilder
    var revealSection: some View {
        if let revealed {
            VStack(alignment: .leading, spacing: 10) {
                Text("Revealed settings, timings & costs").font(.headline)
                Text("Usable: \(revealed.usableTakeSummary) · Preferred: \(revealed.preferredTakeSummary)")
                    .font(.subheadline).foregroundStyle(InstantPrint.frameMuted)
                revealedGrid(revealed)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("Concealed until verdict").font(.headline)
                Text(
                    "Take numbers, recipes, seeds, timings and costs stay hidden until you save your "
                        + "usability, preference and separate checks and choose Reveal settings & costs."
                )
                .font(.callout).foregroundStyle(InstantPrint.frameMuted)
                .fixedSize(horizontal: false, vertical: true)
                Text("Blind review never changes your chosen take, edit trims or original movies.")
                    .font(.caption).foregroundStyle(InstantPrint.frameMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    func revealedGrid(_ comparison: BlindTakeReview.RevealedComparison) -> some View {
        let a = comparison.a
        let b = comparison.b
        let hasRoute = a.routeSummary != nil || b.routeSummary != nil
        let hasDelay = a.delayText != nil || b.delayText != nil
        let hasExecution = a.executionText != nil || b.executionText != nil
        let hasWorkerTiming = a.workerTimingText != nil || b.workerTimingText != nil
        return Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                Text("Clip A · \(a.takeTitle)").bold()
                Text("Clip B · \(b.takeTitle)").bold()
            }
            Divider()
            revealedRow("Model", a.modelTitle, b.modelTitle)
            revealedRow("Recipe", a.recipe, b.recipe)
            revealedRow("Frame", a.frameSummary, b.frameSummary)
            revealedRow("Seed", String(a.seed), String(b.seed))
            if hasRoute {
                revealedRow("Route", a.routeSummary ?? "Unmeasured", b.routeSummary ?? "Unmeasured")
            }
            if a.runLabel != nil || b.runLabel != nil {
                revealedRow("Run", a.runLabel ?? "—", b.runLabel ?? "—")
            }
            GridRow {
                Text("Settings").foregroundStyle(InstantPrint.frameMuted)
                asMadeButton(for: a)
                asMadeButton(for: b)
            }
            Divider()
            revealedRow("Elapsed (Mac)", a.elapsedText, b.elapsedText)
            if hasDelay {
                revealedRow("RunPod delay", a.delayText ?? "Unmeasured", b.delayText ?? "Unmeasured")
            }
            if hasExecution {
                revealedRow("Execution", a.executionText ?? "Unmeasured", b.executionText ?? "Unmeasured")
            }
            if hasWorkerTiming {
                revealedRow("Worker", a.workerTimingText ?? "Unmeasured", b.workerTimingText ?? "Unmeasured")
            }
            revealedRow("Cost", a.costText, b.costText)
            revealedRow("Cost basis", a.costBasis, b.costBasis)
        }
        .font(.callout).monospacedDigit()
    }

    func revealedRow(_ label: String, _ left: String, _ right: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(InstantPrint.frameMuted)
            Text(left).fixedSize(horizontal: false, vertical: true)
            Text(right).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    func asMadeButton(for summary: BlindTakeReview.RevealedTakeSummary) -> some View {
        if let take = takes.first(where: { $0.takeID == summary.takeID }) {
            Button { inspectingSettings = take } label: { Text("As made").underline() }
                .buttonStyle(.plain)
                .help("Inspect original settings for \(summary.takeTitle)")
        } else {
            Text("Unavailable").foregroundStyle(InstantPrint.frameMuted)
        }
    }

    func choiceRow(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.callout).foregroundStyle(InstantPrint.frameMuted)
                .frame(width: 78, alignment: .leading)
            HStack(spacing: 6) { content() }
        }
    }

    func optionButton(
        _ title: String,
        accessibilityLabel: String,
        selected: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(selected ? InstantPrint.developerButton : .secondary)
            .controlSize(.small)
            .disabled(disabled)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    func handleKey(_ key: KeyEquivalent) -> KeyPress.Result {
        switch key {
        case "i": clock.markIn(at: clock.frame)
        case "o": clock.markOut(at: clock.frame)
        case "r": clock.replay()
        default: clock.step(key == .leftArrow ? -1 : 1)
        }
        return .handled
    }

    func reviewMenuTitle(_ review: BlindTakeReview, number: Int) -> String {
        if review.isRevealed,
           let comparison = try? review.revealedComparison(takes: takes, chosenTakeID: chosenTakeID) {
            return "Review \(number) · \(comparison.a.takeTitle) vs \(comparison.b.takeTitle)"
        }
        return review.verdict == nil ? "Review \(number) · Unrevealed" : "Review \(number) · Verdict saved"
    }

    func selectClip(_ reel: TakeReviewClock.Reel) {
        clock.selected = reel.id
        if clock.audible != nil { listen(to: reel) }
    }

    func selectSingleClip(_ reelID: UUID?) {
        clock.selected = reelID
        if let reelID, let reel = clock.reels.first(where: { $0.id == reelID }), clock.audible != nil {
            listen(to: reel)
        }
    }

    func flipAndSyncAudio() {
        clock.flip()
        if let selected = clock.selected,
           let reel = clock.reels.first(where: { $0.id == selected }),
           clock.audible != nil {
            listen(to: reel)
        }
    }

    func listen(to reel: TakeReviewClock.Reel) {
        // Only an explicit Mute clears the selection. A silent reel keeps
        // the listening intent while the clock mutes both players.
        clock.listen(to: .init(reel: reel.id, index: 0))
    }

    func loadOrCreate() {
        errorMessage = nil; statusMessage = nil
        chosenTakeID = (try? project.edit(for: scene.id).chosenTakeByShot[shot.id]).flatMap(UUID.init(uuidString:))
        do {
            var loaded = try project.blindReviews(sceneID: scene.id, shotID: shot.id)
            if let initialReviewID, loaded.contains(where: { $0.id == initialReviewID }) {
                reviews = loaded; activeReviewID = initialReviewID
            } else if let existing = loaded.last(where: { $0.matchesPair(initialPair.0, initialPair.1) }) {
                reviews = loaded; activeReviewID = existing.id
            } else {
                let created = try makeReview(pair: initialPair, swapped: swappedForNewReview)
                if !readOnly { try project.saveBlindReview(created) }
                loaded.append(created); reviews = loaded; activeReviewID = created.id
            }
            selectActiveReview()
        } catch { errorMessage = StudioSession.describe(error) }
    }

    func makeReview(pair: (UUID, UUID), swapped: Bool?) throws -> BlindTakeReview {
        guard let first = takes.first(where: { $0.takeID == pair.0 }),
              let second = takes.first(where: { $0.takeID == pair.1 }) else {
            throw StudioError.message("Choose two saved takes of this shot to compare blind.")
        }
        return try BlindTakeReview.create(
            sceneID: scene.id, shotID: shot.id, first: first, second: second, swapped: swapped ?? Bool.random()
        )
    }

    func selectActiveReview() {
        errorMessage = nil; statusMessage = nil; inspectingSettings = nil
        guard let review = activeReview else {
            revealed = nil; clock.configure([], plannedFrames: shot.frameCount); return
        }
        usability = review.verdict?.usability
        preference = review.verdict?.preference
        criteria = review.verdict?.criteria ?? [:]
        notes = review.verdict?.notes ?? ""
        revealed = review.isRevealed ? (try? review.revealedComparison(takes: takes, chosenTakeID: chosenTakeID)) : nil
        do {
            try clock.configure(project.blindReviewReels(for: review, takes: takes), plannedFrames: shot.frameCount)
        } catch {
            clock.configure([], plannedFrames: shot.frameCount)
            errorMessage = StudioSession.describe(error)
        }
    }

    func saveVerdict() {
        guard var review = activeReview, let usability, let preference else { return }
        errorMessage = nil; statusMessage = nil
        do {
            try review.recordVerdict(BlindTakeReview.Verdict(
                usability: usability, preference: preference, criteria: criteria, notes: notes
            ))
            try project.saveBlindReview(review)
            updateStoredReview(review)
            statusMessage = "Blind verdict saved privately. Choose Reveal settings & costs when ready."
        } catch { errorMessage = StudioSession.describe(error) }
    }

    func revealDetails() {
        guard var review = activeReview else { return }
        errorMessage = nil; statusMessage = nil
        do {
            let comparison = try review.reveal(takes: takes, chosenTakeID: chosenTakeID)
            try project.saveBlindReview(review)
            updateStoredReview(review)
            revealed = comparison
            statusMessage = "Settings, timings and costs revealed. Blind verdict is now locked."
        } catch { errorMessage = StudioSession.describe(error) }
    }

    func startFreshRound() {
        errorMessage = nil; statusMessage = nil
        do {
            guard let review = activeReview else { return }
            let created = try makeReview(pair: (review.slotATakeID, review.slotBTakeID), swapped: nil)
            try project.saveBlindReview(created)
            reviews.append(created); activeReviewID = created.id
            selectActiveReview()
            statusMessage = "Started a fresh randomized blind round."
        } catch { errorMessage = StudioSession.describe(error) }
    }

    func updateStoredReview(_ updated: BlindTakeReview) {
        if let index = reviews.firstIndex(where: { $0.id == updated.id }) { reviews[index] = updated }
    }
}
