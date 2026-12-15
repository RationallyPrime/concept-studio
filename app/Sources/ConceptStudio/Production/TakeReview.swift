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
    @State private var operation = TakeRepair.Operation.span
    @FocusState private var focused: Bool
    @FocusState private var repairFocused: Bool

    var body: some View {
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
                    if playable.count > 1 { takePicker("B", selection: $bID, other: aID) }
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
                }
                HStack(spacing: 18) {
                    ForEach(clock.displayedReels, id: \.id) { reel in
                        if let take = playable.first(where: { $0.takeID == reel.id }) {
                            printView(take, reel: reel)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: clock.displayedReels.count == 2)
                transport
                TakeReviewMarks(clock: clock)
                Divider()
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading) {
                        if current?.request.renderModel == .ltx25 {
                            Text("Repair uses H3 nodes. LTX-2.5 takes can be finished and exported.")
                        }
                        repairPanel.disabled(readOnly || current?.request.renderModel == .ltx25)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    TakeReviewComparison(
                        takes: [aID, bID].compactMap { id in playable.first { $0.id == id } },
                        title: { title($0) }, advanced: session.advancedUser, projectDirectory: project.directory
                    )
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
                Button(chosen == clock.selected ? "Chosen" : "Choose \(title(clock.selected).lowercased())") {
                    clock.pause()
                    choosing = clock.selected
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(PrintButtonStyle(kind: .primary)).fixedSize()
                .disabled(readOnly || current == nil || clock.selected == chosen || choosing != nil)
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
        .onAppear {
            open(); focused = true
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
        .onChange(of: session.compute.jobs.records) { _, _ in refresh() }
        .sheet(isPresented: $repairing) {
            if let current {
                TakeRepairSheet(
                    session: session, project: project, sceneID: scene.id, parent: current,
                    frames: retry?.repair?.frames ?? clock.marked,
                    retry: retry, operation: $operation, attempts: refreshedTakes ?? takes,
                    queued: { requestedChild = $0; refresh() },
                    openCompute: { onClose(); session.workspace = .compute }
                )
            }
        }
        .onChange(of: [aID, bID]) {
            if clock.reels.map(\.id) != [aID, bID].compactMap(\.self) { rebuildPair() }
        }
        .onDisappear { clock.pause() }
        .modifier(TakeChoiceModifier(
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
            Text("Repair \(title(clock.selected).lowercased()) instead of rendering again").font(.headline)
            let start = timecode(clock.marked.lowerBound), end = timecode(clock.marked.upperBound)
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

    private func timecode(_ frame: Int) -> String {
        let seconds = frame / FrameGrid.fps
        return String(format: "%d:%02d.%02d", seconds / 60, seconds % 60, frame % FrameGrid.fps)
    }

    private var playable: [TakeRecord] {
        (refreshedTakes ?? takes).filter {
            $0.shotID == shot.id && $0.completedMovie != nil
        }
    }

    private var current: TakeRecord? {
        playable.first { $0.takeID == clock.selected }
    }

    private func title(_ id: UUID?) -> String {
        (refreshedTakes ?? takes).firstIndex(where: { $0.takeID == id }).map { "Take \($0 + 1)" } ?? "take"
    }

    private func takePicker(_ slot: String, selection: Binding<UUID?>, other: UUID?) -> some View {
        Picker(slot, selection: selection) {
            ForEach(playable.filter { $0.takeID != other }, id: \.takeID) { take in
                Text(title(take.takeID)).tag(Optional(take.takeID))
            }
        }.fixedSize().accessibilityLabel("Take \(slot)")
    }

    private func printView(_ take: TakeRecord, reel: TakeReviewClock.Reel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.black)
                .overlay {
                    if reel.timing.sourceTime(at: clock.frame) == nil {
                        Text("Outside this take").foregroundStyle(.white).accessibilityAddTraits(.isStaticText)
                    } else {
                        TakeReviewPicture(player: reel.player).allowsHitTesting(false)
                            .accessibilityLabel("\(title(reel.id)), shot frame \(clock.frame)")
                    }
                }
            HStack(spacing: 6) {
                Text(title(reel.id)).bold()
                Text("· \(take.displayRecipe)").lineLimit(1)
                if session.advancedUser { Text("· seed \(String(take.request.seed))").lineLimit(1) }
                Spacer(minLength: chosen == reel.id ? 64 : 0)
            }.foregroundStyle(InstantPrint.ink).font(.subheadline)
                .padding(.horizontal, 3).padding(.vertical, 9)
        }
        .padding([.horizontal, .top], 7).background(InstantPrint.paper)
        .overlay { if chosen == reel.id { TakeChosenMark() } }
        .overlay { if clock.selected == reel.id { Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2) } }
        .contentShape(Rectangle()).onTapGesture { clock.selected = reel.id; focused = true }
        .accessibilityAddTraits(clock.selected == reel.id ? [.isSelected, .isButton] : .isButton)
        .accessibilityAction { clock.selected = reel.id }
    }

    private var transport: some View {
        HStack(spacing: 12) {
            Button { clock.toggle() } label: {
                Image(systemName: clock.playing ? "pause.fill" : "play.fill")
            }.keyboardShortcut(.space, modifiers: []).accessibilityLabel(clock.playing ? "Pause" : "Play takes")
            Button { clock.step(-1) } label: { Image(systemName: "backward.frame") }
                .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous frame")
            Button { clock.step(1) } label: { Image(systemName: "forward.frame") }
                .keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next frame")
            Text(timecode(clock.frame)).bold().monospacedDigit()
            let lock = clock.reels.count > 1 ? "both takes locked to shot time" : "shot time"
            Text("frame \(clock.frame) of \(clock.frameCount) · \(lock)")
                .foregroundStyle(InstantPrint.frameMuted).font(.caption)
            Spacer()
            Text("space plays · ← → one frame · I and O mark a span").font(.caption)
                .foregroundStyle(InstantPrint.frameMuted)
            Menu("Marks") {
                Button("Mark in") { clock.markIn(at: clock.frame) }.keyboardShortcut("i", modifiers: [])
                Button("Mark out") { clock.markOut(at: clock.frame) }.keyboardShortcut("o", modifiers: [])
            }.fixedSize().controlSize(.small)
            Picker("Listen", selection: Binding(get: { clock.audible }, set: { clock.listen(to: $0) })) {
                Text("Mute").tag(nil as TakeReviewClock.AudioTrack?)
                ForEach(clock.reels, id: \.id) { reel in
                    ForEach(0 ..< reel.audioTracks, id: \.self) { index in
                        Text(reel.audioTracks > 1 ? "\(title(reel.id)) · track \(index + 1)" : title(reel.id))
                            .tag(Optional(TakeReviewClock.AudioTrack(reel: reel.id, index: index)))
                    }
                }
            }.fixedSize()
        }
    }

    private func open() {
        do {
            chosen = try project.edit(for: scene.id).chosenTakeByShot[shot.id].flatMap(UUID.init(uuidString:))
        } catch { session.errorMessage = StudioSession.describe(error) }
        if let selected = playable.first(where: { $0.id == selectedTakeID }), selected.isRefinement,
           let parent = playable.first(where: { $0.id == selected.parentTakeID }) {
            aID = parent.id
            bID = selected.id
            clock.selected = selected.id
            rebuildPair()
            return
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

    private func compareRepair(_ child: TakeRecord) -> Bool {
        guard let repair = child.repair, let parent = reel(child.parentTakeID), let repaired = reel(child.id)
        else { return false }
        aID = parent.id
        bID = repaired.id
        clock.compareRepair(parent: parent, child: repaired, frames: repair.frames, plannedFrames: shot.frameCount)
        return true
    }

    private func reel(_ id: UUID?) -> TakeReviewClock.Reel? {
        guard let id, let take = playable.first(where: { $0.takeID == id }),
              let output = take.playableOutput, let media = output.media,
              let timing = TakeReviewTiming(media: media) else { return nil }
        do {
            let url = try project.reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: id)
            return .init(id: id, url: url, timing: timing, audioTracks: media.audioTracks)
        } catch { session.errorMessage = StudioSession.describe(error); return nil }
    }

    private func rebuildPair() {
        clock.configure([aID, bID].compactMap { reel($0) }, plannedFrames: shot.frameCount)
    }
}
