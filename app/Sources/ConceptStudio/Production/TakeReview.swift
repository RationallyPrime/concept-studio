import PrevisCore
import SwiftUI

struct TakeReview: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    let selectedTakeID: UUID
    let onClose: () -> Void
    let onChoose: (UUID) -> Void
    @State private var clock = TakeReviewClock()
    @State private var aID: UUID?
    @State private var bID: UUID?
    @State private var chosen: UUID?
    @State private var pending: TakeChoice?
    @State private var preparation: Task<Void, Never>?
    @State private var inspecting = false
    @FocusState private var focused: Bool

    var body: some View {
        @Bindable var clock = clock
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Button { onClose() } label: { Label(shot.name, systemImage: "chevron.left") }
                    .help("Close Take review").keyboardShortcut(.cancelAction)
                Divider().frame(height: 22)
                Text("Take review").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Compare mode", selection: $clock.mode) {
                    ForEach(TakeReviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize().disabled(bID == nil)
            }
            HStack {
                takePicker("A", selection: $aID, other: bID)
                if playable.count > 1 { takePicker("B", selection: $bID, other: aID) }
                Spacer()
                if clock.mode == .flip {
                    Button("Flip A/B") { clock.flip() }
                } else if clock.mode == .one, bID != nil {
                    Picker("View", selection: $clock.selected) {
                        Text("A").tag(aID)
                        Text("B").tag(bID)
                    }.pickerStyle(.segmented).fixedSize()
                }
            }
            HStack(spacing: 18) {
                ForEach(clock.displayedReels, id: \.id) { reel in
                    if let take = playable.first(where: { $0.takeID == reel.id }) {
                        printView(take, reel: reel)
                    }
                }
            }
            transport
            TakeReviewMarks(clock: clock)
            HStack {
                Button("I · Mark in") { clock.markIn(at: clock.frame) }.keyboardShortcut("i", modifiers: [])
                Button("O · Mark out") { clock.markOut(at: clock.frame) }.keyboardShortcut("o", modifiers: [])
                Text("Marked frames \(clock.marked.lowerBound)–\(clock.marked.upperBound - 1)")
                    .monospacedDigit().foregroundStyle(InstantPrint.frameMuted)
                Spacer()
                Button("Original settings") { inspecting = true }.disabled(current == nil)
                    .popover(isPresented: $inspecting) {
                        if let current {
                            ScrollView {
                                TakeSettingsDetails(take: current, projectDirectory: project.directory).padding(18)
                            }
                            .frame(width: 460, height: 380)
                        }
                    }
            }
            Divider()
            HStack(spacing: 14) {
                Text(shot.name).font(.headline).lineLimit(1)
                Spacer()
                ComputeFooterLine(session: session, didOpen: onClose)
                ComputeStopButton(session: session)
                Button(chosen == clock.selected ? "Chosen" : "Choose \(title(clock.selected).lowercased())") {
                    choose()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .buttonStyle(PrintButtonStyle(kind: .primary)).fixedSize()
                .disabled(current == nil || clock.selected == chosen || preparation != nil)
            }
        }
        .padding(.horizontal, 26).padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(InstantPrint.frameText)
        .background(InstantPrint.frame)
        .environment(\.colorScheme, .dark)
        .focusable().focused($focused).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            clock.step(press.key == .leftArrow ? -1 : 1)
            return .handled
        }
        .onAppear { open(); focused = true }
        .onChange(of: [aID, bID]) { rebuildPair() }
        .onDisappear { preparation?.cancel(); clock.pause() }
        .alert("Replace the chosen take?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { choice in
            Button("Keep current take", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Accept trims and choose") { apply(choice) }
        } message: { choice in
            Text(choice.affected.joined(separator: "\n"))
        }
    }

    private var playable: [TakeRecord] {
        takes.filter { $0.shotID == shot.id && $0.playableOutput != nil }
    }

    private var current: TakeRecord? {
        playable.first { $0.takeID == clock.selected }
    }

    private func title(_ id: UUID?) -> String {
        takes.firstIndex(where: { $0.takeID == id }).map { "Take \($0 + 1)" } ?? "take"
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
            ZStack {
                Color.black
                if reel.timing.sourceTime(at: clock.frame) == nil {
                    Text("Outside this take").foregroundStyle(.white).accessibilityAddTraits(.isStaticText)
                } else {
                    TakeReviewPicture(player: reel.player)
                        .accessibilityLabel("\(title(reel.id)), shot frame \(clock.frame)")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 6) {
                Text(title(reel.id)).bold()
                Text("· \(take.request.recipeID.title) · seed \(take.request.seed)").lineLimit(1)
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
            Text("Frame \(clock.frame) of \(clock.frameCount) · shot time").monospacedDigit()
            Spacer()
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
        let ids = playable.map(\.takeID)
        clock.selected = ids.contains(selectedTakeID) ? selectedTakeID : ids.first
        aID = ids.first(where: { $0 == chosen }) ?? ids.first
        bID = clock.selected != aID ? clock.selected : ids.first(where: { $0 != aID })
        rebuildPair()
    }

    private func rebuildPair() {
        let reels = [aID, bID].compactMap { id -> TakeReviewClock.Reel? in
            guard let id, let take = playable.first(where: { $0.takeID == id }),
                  let output = take.playableOutput, let media = output.media,
                  let timing = TakeReviewTiming(media: media) else { return nil }
            do {
                let url = try project.reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: id)
                return .init(id: id, url: url, timing: timing, audioTracks: media.audioTracks)
            } catch { session.errorMessage = StudioSession.describe(error); return nil }
        }
        clock.configure(reels, plannedFrames: shot.frameCount)
    }

    private func choose() {
        guard let selected = clock.selected, preparation == nil else { return }
        clock.pause()
        preparation = Task { @MainActor in
            defer { preparation = nil }
            do {
                let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: selected)
                try Task.checkCancellation()
                if choice.affected.isEmpty { apply(choice) } else { pending = choice }
            } catch is CancellationError {
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
    }

    private func apply(_ choice: TakeChoice) {
        do {
            try project.commitChoice(choice)
            chosen = choice.takeID
            onChoose(choice.takeID)
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}
