import PrevisCore
import SwiftUI

struct TakeReview: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    @State private var refreshedTakes: [TakeRecord]?
    @State private var reportedUnreadable = 0
    @State private var repairing = false
    @State private var retry: TakeRecord?
    @State private var requestedChild: UUID?
    let selectedTakeID: UUID
    var readOnly = false
    var openingRepair = false
    let onClose: () -> Void
    let onChoose: (UUID) -> Void
    @State private var clock = TakeReviewClock()
    @State private var aID: UUID?
    @State private var bID: UUID?
    @State private var chosen: UUID?
    @State private var choosing: UUID?
    @State private var rehearsal: TakeRehearsal?
    @State private var rehearsedID: UUID?
    @State private var rehearsing: Task<Void, Never>?
    @State private var rehearsalFolder: URL?
    @State private var operation = TakeRepair.Operation.span
    @State private var blindPair: BlindPair?
    @FocusState private var focused: Bool
    @FocusState private var repairFocused: Bool

    fileprivate struct BlindPair: Equatable {
        let first: UUID
        let second: UUID
    }

    var body: some View {
        Group {
            if let blindPair {
                BlindTakeReviewView(
                    session: session,
                    project: project,
                    scene: scene,
                    shot: shot,
                    takes: refreshedTakes ?? takes,
                    initialPair: (blindPair.first, blindPair.second),
                    readOnly: readOnly,
                    onClose: {
                        self.blindPair = nil
                        rebuildPair()
                    }
                )
            } else {
                reviewBody
            }
        }
        .onAppear { openOnAppear() }
        .onDisappear {
            clock.pause()
            rehearsing?.cancel()
            if let rehearsalFolder { try? FileManager.default.removeItem(at: rehearsalFolder) }
        }
    }

    private var reviewBody: some View {
        @Bindable var clock = clock
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("ConceptStudio").fontWeight(.bold)
                Spacer()
                Text("\(project.name) › \(scene.name) › \(shot.name)").foregroundStyle(InstantPrint.frameMuted)
            }.font(.subheadline).padding(.leading, 78).padding(.trailing, 24).frame(height: 38)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button { onClose() } label: { Label(shot.name, systemImage: "arrow.left") }
                        .buttonStyle(.plain).help("Close Take review").keyboardShortcut(.cancelAction)
                    Divider().frame(height: 20)
                    Text("Take review").font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    takePicker("A", selection: $aID, other: bID)
                    if playable.count > 1 || canRehearse {
                        takePicker("B", selection: $bID, other: aID, rehearsal: canRehearse)
                    }
                    if rehearsing != nil { ProgressView().controlSize(.small).help("Opening the rehearsal") }
                    Picker("Compare mode", selection: $clock.mode) {
                        ForEach(TakeReviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(bID == nil)
                    if clock.mode == .flip {
                        Button("Flip A/B") { clock.flip() }
                    } else if clock.mode == .one, bID != nil {
                        Picker("View", selection: $clock.selected) {
                            Text("A").tag(aID)
                            Text("B").tag(bID)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    if let pair = blindCandidatePair {
                        Button("Blind A/B…") {
                            clock.configure([], plannedFrames: shot.frameCount)
                            blindPair = pair
                        }
                        .help("Compare two saved takes blind before revealing settings, timings and costs")
                    }
                }
                HStack(spacing: 18) {
                    ForEach(clock.displayedReels, id: \.id) { reel in
                        printView(playable.first { $0.takeID == reel.id }, reel: reel)
                    }
                }
                .fixedSize(horizontal: false, vertical: clock.displayedReels.count == 2)
                TakeReviewTransport(
                    clock: clock, cues: cues, title: title, comparesRehearsal: bID == Self.rehearsalID, sent: made
                )
                TakeReviewMarks(clock: clock, cues: cues)
                Divider()
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading) {
                        if current?.request.renderModel == .ltx25 {
                            Text("Repair uses H3 nodes. LTX-2.5 takes can be finished and exported.")
                        }
                        repairPanel.disabled(readOnly || current?.request.renderModel == .ltx25)
                        if let current {
                            TakeMaskActions(
                                session: session, project: project, sceneID: scene.id, take: current,
                                takeName: title(target), clock: clock, made: showNewSet
                            ).disabled(readOnly)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    TakeReviewComparison(
                        takes: [aID, bID].compactMap { id in playable.first { $0.id == id } },
                        title: { title($0) }, advanced: session.advancedUser, projectDirectory: project.directory
                    )
                    // The table's empty corner. A row of its own does not fit the smallest window.
                    .overlay(alignment: .topLeading) {
                        TakeExcerptButton(
                            session: session,
                            project: project, sceneID: scene.id,
                            take: clock.selected == Self.rehearsalID ? nil : current,
                            shotName: shot.name, takeName: title(target), clock: clock
                        ).disabled(readOnly).controlSize(.small).fixedSize().offset(y: -3)
                    }
                }.padding(.bottom, 10)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 26).padding(.vertical, 16)
            Divider()
            HStack(spacing: 14) {
                Text(shot.name).font(.headline).lineLimit(1)
                Divider().frame(height: 18)
                Text(footerDetail).font(.subheadline).lineLimit(1)
                Spacer(minLength: 4)
                ComputeFooterLine(session: session, didOpen: onClose)
                ComputeStopButton(session: session)
                Button(chosen == target ? "Chosen" : "Choose \(title(target).lowercased())") {
                    clock.pause()
                    choosing = target
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(PrintButtonStyle(kind: .primary)).fixedSize()
                .disabled(readOnly || current == nil || target == chosen || choosing != nil)
            }.padding(.horizontal, 22).frame(height: 64)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(InstantPrint.frameText)
        .background(InstantPrint.frame)
        .environment(\.colorScheme, .dark)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, "i", "o"]) { press in
            switch press.key {
            case "i": clock.markIn(at: clock.frame)
            case "o": clock.markOut(at: clock.frame)
            default: clock.step(press.key == .leftArrow ? -1 : 1)
            }
            return .handled
        }
        .onChange(of: session.compute.jobs.records) { _, _ in refresh() }
        .onChange(of: session.outsideEdits) { readChoice() }
        .sheet(isPresented: $repairing) {
            if let current {
                TakeRepairSheet(
                    session: session,
                    project: project, sceneID: scene.id, parent: current,
                    frames: retry?.repair?.frames ?? clock.marked,
                    retry: retry, operation: $operation, attempts: refreshedTakes ?? takes,
                    queued: { requestedChild = $0; refresh() },
                    openCompute: { onClose(); session.workspace = .compute }
                )
            }
        }
        .onChange(of: [aID, bID]) {
            if blindPair == nil, clock.reels.map(\.id) != [aID, bID].compactMap(\.self) { rebuildPair() }
        }
        .modifier(TakeChoiceModifier(
            session: session,
            project: project,
            sceneID: scene.id,
            shotID: shot.id,
            requested: $choosing,
            onChoose: { chosen = $0; onChoose($0) },
            onError: { session.errorMessage = StudioSession.describe($0) }
        ))
    }

    private var footerDetail: String {
        let selection = chosen.map { title($0) + " chosen" } ?? "No take chosen"
        let other = [bID, aID].compactMap(\.self).first { $0 != chosen }
        return other.map { selection + " · comparing with " + title($0).lowercased() } ?? selection
    }

    private var repairPanel: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Repair \(title(target).lowercased()) instead of rendering again").font(.headline)
            let start = TakeReviewTransport.timecode(clock.marked.lowerBound),
                end = TakeReviewTransport.timecode(clock.marked.upperBound)
            Text("A repair creates another take from the span between \(start) and \(end).")
                .font(.callout).foregroundStyle(InstantPrint.frameMuted)
            Picker("What to repair", selection: $operation) {
                Text("The whole span").tag(TakeRepair.Operation.span)
                Text("Only the marked region").tag(TakeRepair.Operation.region)
                Text("A line of dialogue").tag(TakeRepair.Operation.dialogue)
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
            HStack {
                Button(operation.rawValue + "…") {
                    retry = nil
                    clock.scrub(to: clock.marked.lowerBound)
                    repairing = true
                }.disabled(current == nil).focused($repairFocused)
                if let quote = ProductionOperationQuote(rental: session.compute.rental), let current {
                    let estimate = TakeRepair.estimate(
                        attempts: refreshedTakes ?? takes,
                        parent: current,
                        operation: operation,
                        frames: clock.marked,
                        quote: quote
                    )
                    Text(estimate
                        .map { $0.description(for: "this span", sample: $0.samples == 1 ? "repair" : "repairs") }
                        ?? StudioMoney.perHour(quote.hourlyRate) + " · duration unmeasured").font(.caption)

                } else {
                    Text("Compute quotes the GPU before repair.").font(.caption)
                }
            }
        }
    }

    private var playable: [TakeRecord] {
        (refreshedTakes ?? takes).filter {
            $0.shotID == shot.id && $0.completedMovie != nil
        }
    }

    /// The B choice that shows the blocking instead of another take.
    private static let rehearsalID = UUID()

    /// Choosing and repairing act on the take, also while the rehearsal is the picture in view.
    private var target: UUID? {
        clock.selected == Self.rehearsalID ? aID : clock.selected
    }

    private var canRehearse: Bool {
        shot.hasBlocking(in: scene) || sentGuide
    }

    private var sentGuide: Bool {
        source?.controlInput != nil
    }

    /// The take behind A that was rendered from the blocking.
    private var source: TakeRecord? {
        playable.first { $0.id == aID }.map {
            ProductionProject.rehearsedTake(for: $0, among: refreshedTakes ?? takes)
        }
    }

    private var cues: [TakeCue] {
        if bID == Self.rehearsalID, let rehearsal { return rehearsal.cues }
        return made.map { ProductionProject.submittedCues(for: $0, scene: scene, shot: shot) } ?? []
    }

    /// The take whose inputs the cues describe. Cues from blocking edited since then were never sent.
    private var made: TakeRecord? {
        if bID == Self.rehearsalID, rehearsal?.source == .rebuilt(editedSince: true) { return nil }
        return current.map { ProductionProject.rehearsedTake(for: $0, among: refreshedTakes ?? takes) }
    }

    private var current: TakeRecord? {
        playable.first { $0.takeID == target }
    }

    private func title(_ id: UUID?) -> String {
        if id == Self.rehearsalID { return "Rehearsal" }
        return (refreshedTakes ?? takes).firstIndex(where: { $0.takeID == id }).map { "Take \($0 + 1)" } ?? "take"
    }

    private func takePicker(
        _ slot: String, selection: Binding<UUID?>, other: UUID?, rehearsal: Bool = false
    ) -> some View {
        Picker(slot, selection: selection) {
            ForEach(playable.filter { $0.takeID != other }, id: \.takeID) { take in
                Text(title(take.takeID)).tag(Optional(take.takeID))
            }
            if rehearsal { Text("Rehearsal").tag(Optional(Self.rehearsalID)) }
        }.fixedSize().accessibilityLabel("Take \(slot)")
    }

    private func printView(_ take: TakeRecord?, reel: TakeReviewClock.Reel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.black)
                .overlay {
                    if reel.timing.sourceTime(at: clock.frame) == nil {
                        Text(take == nil ? "Outside this rehearsal" : "Outside this take").foregroundStyle(.white)
                            .accessibilityAddTraits(.isStaticText)
                    } else {
                        TakeReviewPicture(player: reel.player).allowsHitTesting(false)
                            .accessibilityLabel("\(title(reel.id)), shot frame \(clock.frame)")
                    }
                }
            HStack(spacing: 6) {
                Text(title(reel.id)).bold()
                if let take {
                    Text("· \(take.displayRecipe)").lineLimit(1)
                    if session.advancedUser { Text("· seed \(String(take.request.seed))").lineLimit(1) }
                } else if let rehearsal {
                    Text("· \(rehearsal.source.label)").lineLimit(1).help(rehearsal.source.label)
                }
                Spacer(minLength: 0)
                if chosen == reel.id { TakeChosenMark() }
            }.foregroundStyle(InstantPrint.ink).font(.subheadline)
                .padding(.horizontal, 3).padding(.vertical, 9)
        }
        .padding([.horizontal, .top], 7).background(InstantPrint.paper)
        .overlay { if clock.selected == reel.id { Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2) } }
        .contentShape(Rectangle()).onTapGesture { clock.selected = reel.id; focused = true }
        .accessibilityAddTraits(clock.selected == reel.id ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { clock.selected = reel.id }
    }

    private func readChoice() {
        do {
            chosen = try project.edit(for: scene.id).chosenTakeByShot[shot.id].flatMap(UUID.init(uuidString:))
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func open() {
        readChoice()
        if let selected = playable.first(where: { $0.id == selectedTakeID }),
           selected.isRefinement || selected.recomposition != nil,
           let parent = playable.first(where: { $0.id == selected.parentTakeID }) {
            return compare(parent.id, with: selected.id)
        }
        if let selected = takes.first(where: { $0.id == selectedTakeID }), let repair = selected.repair,
           let parent = playable.first(where: { $0.id == selected.parentTakeID }) {
            if selected.execution.state == .failed, !readOnly {
                aID = parent.id
                clock.selected = parent.id
                rebuildPair()
                clock.scrub(to: repair.frames.lowerBound)
                retry = selected
                repairing = true
                return
            }
            if compareRepair(selected) { return }
        }
        let ids = playable.map(\.takeID)
        clock.selected = ids.contains(selectedTakeID) ? selectedTakeID : ids.first
        aID = ids.first(where: { $0 == chosen }) ?? ids.first
        bID = clock.selected != aID ? clock.selected : ids.first(where: { $0 != aID })
        // A lone take opens beside the guide it was sent. Redrawing one waits to be asked for.
        if bID == nil, sentGuide { bID = Self.rehearsalID }
        rebuildPair()
    }

    private func refresh() {
        do {
            let shown = try project.readableTakes(sceneID: scene.id, shotID: shot.id)
            refreshedTakes = shown.takes
            // Job updates refresh often: report the skipped count once per change, not on every refresh.
            if shown.unreadable != reportedUnreadable {
                reportedUnreadable = shown.unreadable
                if shown.unreadable > 0 {
                    session.errorMessage = ProductionProject.unreadableTakesNotice(shown.unreadable)
                }
            }
            if let child = playable.first(where: { $0.id == requestedChild }), compareRepair(child) {
                requestedChild = nil
            }
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func showNewSet(_ child: TakeRecord) {
        refresh()
        guard let parent = child.parentTakeID, playable.contains(where: { $0.id == child.id }) else { return }
        compare(parent, with: child.id)
    }

    private func compare(_ parent: UUID, with child: UUID) {
        aID = parent
        bID = child
        clock.selected = child
        rebuildPair()
    }

    private func compareRepair(_ child: TakeRecord) -> Bool {
        guard let repair = child.repair, let parent = reel(child.parentTakeID), let repaired = reel(child.id)
        else { return false }
        aID = parent.id
        bID = repaired.id
        clock.compareRepair(parent: parent, child: repaired, frames: repair.frames, plannedFrames: shot.frameCount)
        return true
    }

    private func reel(_ id: UUID?) -> TakeReviewClock.Reel? {
        if id == Self.rehearsalID {
            guard let rehearsal, rehearsedID == aID, let timing = TakeReviewTiming(media: rehearsal.media)
            else { return nil }
            return .init(id: Self.rehearsalID, url: rehearsal.url, timing: timing)
        }
        guard let id, let take = playable.first(where: { $0.takeID == id }) else { return nil }
        do {
            return try project.reviewReel(for: take, sceneID: scene.id)
        } catch { session.errorMessage = StudioSession.describe(error); return nil }
    }
}

private extension TakeReview {
    func rebuildPair() {
        clock.check(nil)
        rehearsing?.cancel()
        rehearsing = nil
        if bID == Self.rehearsalID, rehearsedID != aID { openRehearsal() }
        // One picture alone set the view to One. Show both again once there are two.
        if clock.reels.count == 1, bID != nil { clock.mode = .sideBySide }
        clock.configure([aID, bID].compactMap { reel($0) }, plannedFrames: shot.frameCount)
    }

    func openRehearsal() {
        rehearsal = nil
        rehearsedID = nil
        guard let source, let take = aID else { return }
        let folder = rehearsalFolder ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("rehearsal-\(UUID().uuidString)")
        rehearsalFolder = folder
        rehearsing = Task {
            do {
                let opened = try await project.rehearsal(for: source, scene: scene, shot: shot, temporary: folder)
                try Task.checkCancellation()
                rehearsal = opened
                rehearsedID = take
                rebuildPair()
            } catch {
                guard !Task.isCancelled else { return }
                rehearsing = nil
                session.errorMessage = StudioSession.describe(error)
                bID = playable.first { $0.id != aID }?.id
            }
        }
    }

    var blindCandidatePair: BlindPair? {
        let ids = playable.map(\.takeID)
        guard ids.count >= 2 else { return nil }
        if let aID, let bID, aID != bID, ids.contains(aID), ids.contains(bID) {
            return BlindPair(first: aID, second: bID)
        }
        if let aID, ids.contains(aID), let other = ids.first(where: { $0 != aID }) {
            return BlindPair(first: aID, second: other)
        }
        return BlindPair(first: ids[0], second: ids[1])
    }

    func openOnAppear() {
        open()
        focused = true
        if openingRepair, !readOnly, current?.request.renderModel != .ltx25 {
            guard let current, current.id == (retry?.parentTakeID ?? selectedTakeID) else {
                onClose()
                session.errorMessage = "This take must finish collecting and have a readable movie before repair."
                return
            }
            if !repairing, let media = current.completedMovie?.media {
                clock.markOut(at: media.frameCount - 1)
                repairFocused = true
            }
        }
    }
}

private extension ProductionProject {
    /// A take's delivered movie with its measured timing, ready to play. Nil when it was never measured.
    func reviewReel(for take: TakeRecord, sceneID: SceneID) throws -> TakeReviewClock.Reel? {
        guard let output = take.playableOutput, let media = output.media,
              let timing = TakeReviewTiming(media: media) else { return nil }
        let url = try reviewMovieURL(output, sceneID: sceneID, shotID: take.shotID, takeID: take.takeID)
        return .init(id: take.takeID, url: url, timing: timing, audioTracks: media.audioTracks)
    }
}
