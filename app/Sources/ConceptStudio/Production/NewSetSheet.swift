import AppKit
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

/// What can be done with a mask of the take in view.
struct TakeMaskActions: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let takeName: String
    let clock: TakeReviewClock
    let made: (TakeRecord) -> Void

    var body: some View {
        HStack {
            RepairMaskButton(
                session: session, project: project, sceneID: sceneID, take: take, takeName: takeName,
                marked: clock.marked, opening: clock.pause
            )
            NewSetButton(
                session: session, project: project, sceneID: sceneID, take: take, takeName: takeName,
                frame: clock.frame, opening: clock.pause, made: made
            )
        }
    }
}

struct NewSetButton: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let takeName: String
    let frame: Int
    let opening: () -> Void
    let made: (TakeRecord) -> Void
    @State private var opened: Opened?

    private struct Opened: Identifiable {
        let id = UUID()
        let mask: RepairMask
    }

    var body: some View {
        Button("New set…") {
            opening()
            do { opened = try Opened(mask: project.wholeMask(for: take, sceneID: sceneID)) } catch {
                session.errorMessage = StudioSession.describe(error)
            }
        }
        .help("Put this performance over another picture or movie, using its approved mask")
        .sheet(item: $opened) { opened in
            NewSetSheet(
                project: project, sceneID: sceneID, take: take, takeName: takeName, mask: opened.mask,
                frame: frame, made: made
            )
        }
    }
}

/// Choose the new set, check the edges at full size, then make a new take on the Mac.
struct NewSetSheet: View {
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let takeName: String
    let mask: RepairMask
    let made: (TakeRecord) -> Void
    let pick: @MainActor () -> URL?
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Chosen?
    @State private var loading = false
    @State private var kept = TakeRecomposition.Kept.rest
    @State private var frame: Int
    @State private var actualSize = false
    @State private var shown: (picture: CGImage, look: Look)?
    @State private var work: Task<Void, Never>?
    @State private var finished = 0
    @State private var problem: String?

    init(
        project: ProductionProject, sceneID: String, take: TakeRecord, takeName: String, mask: RepairMask,
        frame: Int, pick: @escaping @MainActor () -> URL? = NewSetSheet.askForSet, made: @escaping (TakeRecord) -> Void
    ) {
        self.project = project
        self.sceneID = sceneID
        self.take = take
        self.takeName = takeName
        self.mask = mask
        self.made = made
        self.pick = pick
        _frame = State(initialValue: min(max(frame, mask.frames.lowerBound), mask.frames.upperBound - 1))
    }

    /// One choice of a file, by its bytes. Choosing the same file again is a new choice.
    private struct Chosen {
        let id = UUID()
        let file: URL
        let digest: String
        let backdrop: PerformanceComposite.Backdrop
    }

    private struct Look: Equatable {
        let set: UUID?
        let kept: TakeRecomposition.Kept
        let frame: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New set for \(takeName.lowercased())").font(.title2.bold())
            Text("This runs on your Mac. The performance and its sound stay as they are, in a new take.")
            HStack {
                Button(chosen == nil ? "Choose a set…" : "Choose another…", action: choose)
                Text(chosen?.file.lastPathComponent ?? "A picture, or a 24 fps movie at least as long as the take.")
                    .lineLimit(1).truncationMode(.middle)
            }.disabled(work != nil || loading)
            Picker("Keep from the take", selection: $kept) {
                ForEach(TakeRecomposition.Kept.allCases, id: \.self) { Text($0.title).tag($0) }
            }.fixedSize().disabled(work != nil)
            preview.frame(height: 360)
            HStack {
                Slider(
                    value: Binding(get: { Double(frame) }, set: { frame = Int($0.rounded()) }),
                    in: Double(mask.frames.lowerBound) ... Double(max(mask.frames.upperBound - 1, 1))
                ).accessibilityLabel("Frame")
                Text("Frame \(frame)").monospacedDigit()
                Toggle("Actual size", isOn: $actualSize)
            }.disabled(chosen == nil)
            Text("Check hair, feet and coloured edges at actual size. The light and shadows are not matched.")
                .font(.callout)
            if let problem { Text(problem).foregroundStyle(InstantPrint.attentionText).textSelection(.enabled) }
            HStack {
                if work != nil {
                    ProgressView(value: Double(finished), total: Double(mask.frames.count)).frame(width: 160)
                    Button("Stop") { work?.cancel() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(work != nil)
                Button("Make take", action: make).keyboardShortcut(.defaultAction)
                    .disabled(work != nil || !previewed)
            }
        }
        .padding(22).frame(width: 720)
        .environment(\.colorScheme, .light)
        .interactiveDismissDisabled(work != nil)
        .onDisappear { work?.cancel() }
        .task(id: look) { await draw(look) }
    }

    private var look: Look {
        Look(set: chosen?.id, kept: kept, frame: frame)
    }

    /// A frame of this exact choice is on screen. Another frame of it may still be loading.
    private var previewed: Bool {
        guard let chosen, let shown else { return false }
        return shown.look.set == chosen.id && shown.look.kept == kept
    }

    @ViewBuilder private var preview: some View {
        if previewed, let shown {
            let picture = Image(decorative: shown.picture, scale: 1)
            if actualSize {
                ScrollView([.horizontal, .vertical]) { picture }.frame(maxWidth: .infinity)
            } else {
                picture.resizable().scaledToFit().frame(maxWidth: .infinity)
            }
        } else {
            Color.black.overlay {
                if chosen == nil, !loading {
                    Text("Choose a set to see it behind the performance.").foregroundStyle(.white)
                } else if problem == nil { ProgressView().controlSize(.small) }
            }
        }
    }

    private static func askForSet() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie]
        panel.message = "Choose the new set."
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func choose() {
        guard let file = pick(), let media = take.completedMovie?.media else { return }
        chosen = nil
        shown = nil
        problem = nil
        loading = true
        Task {
            defer { loading = false }
            do {
                let digest = try await ProductionProject.digest(file)
                let backdrop = try await project.backdrop(file, for: media)
                chosen = Chosen(file: file, digest: digest, backdrop: backdrop)
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func draw(_ look: Look) async {
        guard let chosen else { return }
        do {
            let picture = try await project.recomposedFrame(
                look.frame, of: take, sceneID: sceneID, mask: mask, kept: look.kept, over: chosen.backdrop
            )
            try Task.checkCancellation()
            shown = picture.map { ($0, look) }
            problem = nil
        } catch {
            guard !Task.isCancelled else { return }
            shown = nil
            problem = StudioSession.describe(error)
        }
    }

    private func make() {
        guard let chosen else { return }
        problem = nil
        finished = 0
        work = Task {
            defer { work = nil }
            do {
                let child = try await project.recompose(
                    takeID: take.id, sceneID: sceneID, shotID: take.shotID, over: chosen.file,
                    digest: chosen.digest, kept: kept,
                    progress: { finished = $0 + 1 }
                )
                made(child)
                dismiss()
            } catch {
                if !Task.isCancelled { problem = StudioSession.describe(error) }
            }
        }
    }
}
