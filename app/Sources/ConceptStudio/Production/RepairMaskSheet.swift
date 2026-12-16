import PrevisCore
import SwiftUI

/// Follow one garment or area through the marked frames, correct it, and approve the part that holds.
struct RepairMaskSheet: View {
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let takeName: String
    let movie: URL
    let media: TakeMedia
    let marked: Range<Int>
    @Environment(\.dismiss) private var dismiss
    @State var mask: RepairMask
    @State var frame: Int
    /// Nil edits the part to change. Otherwise one protected area.
    @State private var editing: UUID?
    @State private var stroke: [CGPoint] = []
    @State private var shown: CGImage?
    @State private var approving: Range<Int>
    @State private var work: Task<Void, Never>?
    @State private var problem: String?

    init(
        project: ProductionProject, sceneID: String, take: TakeRecord, takeName: String, movie: URL, media: TakeMedia,
        marked: Range<Int>, mask: RepairMask
    ) {
        self.project = project
        self.sceneID = sceneID
        self.take = take
        self.takeName = takeName
        self.movie = movie
        self.media = media
        self.marked = marked
        _mask = State(initialValue: mask)
        _frame = State(initialValue: mask.frames.lowerBound)
        _approving = State(initialValue: mask.approval?.frames ?? mask.frames)
    }

    /// The saved mask for this movie, or an empty one over the marked frames.
    static func open(_ take: TakeRecord, sceneID: String, marked: Range<Int>, in project: ProductionProject) throws
        -> RepairMask {
        guard let output = take.completedMovie, let media = output.media, TakeRepair.onShotGrid(media),
              !marked.isEmpty, marked.lowerBound >= 0, marked.upperBound <= media.frameCount else {
            throw StudioError.message("Mark an interval within a delivered 24 fps take.")
        }
        if let saved = try project.repairMask(for: take, sceneID: sceneID) {
            guard saved.sourceDigest == output.digest, saved.width == media.width, saved.height == media.height else {
                throw StudioError.message("This take’s mask was drawn on another movie. Restore the original movie.")
            }
            return saved
        }
        return RepairMask(sourceDigest: output.digest, width: media.width, height: media.height, frames: marked)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Mask for \(takeName.lowercased())").font(.title2.bold())
            Text("Follow one garment or area through frames \(Self.span(mask.frames)). This runs on your Mac.")
            if mask.frames != marked {
                HStack {
                    Text("Your marks are now \(Self.span(marked)).")
                    Button("Use these marks") { edit { $0.frames = marked }; approving = marked; move(to: frame) }
                }.font(.callout).disabled(work != nil)
            }
            tools
            picture.frame(height: 330)
            RepairMaskTimeline(mask: mask, frame: $frame)
            frameControls
            Divider()
            approval
            if let problem { Text(problem).foregroundStyle(InstantPrint.attentionText).textSelection(.enabled) }
            HStack {
                if work != nil {
                    ProgressView().controlSize(.small)
                    Button("Stop") { work?.cancel() }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(work != nil)
            }
        }
        .padding(22).frame(width: 720)
        .environment(\.colorScheme, .light)
        .interactiveDismissDisabled(work != nil)
        .onDisappear { work?.cancel() }
        .task(id: ShownFrame(mask: mask, frame: frame)) { show() }
    }

    private var tools: some View {
        HStack {
            Picker("Draw", selection: $editing) {
                Text(mask.prepared == nil ? "The part to change" : "Prepared pictures").tag(UUID?.none)
                ForEach(Array(mask.protected.enumerated()), id: \.element.id) { index, region in
                    Text("Protected area \(index + 1)").tag(Optional(region.id))
                }
            }.fixedSize()
            Button("Protect an area") {
                let region = RepairMaskRegion()
                edit { $0.protected.append(region) }
                editing = region.id
            }.help("Keep hands, or someone crossing in front, out of the mask")
            if let editing {
                Button("Remove area") {
                    self.editing = nil
                    edit { $0.protected.removeAll { $0.id == editing } }
                }
            }
            Spacer()
            if mask.prepared == nil {
                Menu("Use prepared pictures") {
                    Button("White marks the part to change…") { importPictures(whiteKeeps: false) }
                    Button("White marks the part to keep…") { importPictures(whiteKeeps: true) }
                }.fixedSize()
            } else {
                Button("Remove prepared pictures") { edit { $0.prepared = nil } }
            }
        }.disabled(work != nil)
    }

    private var picture: some View {
        GeometryReader { view in
            let rect = RepairRegion.picture(in: view.size, width: mask.width, height: mask.height)
            let scale = rect.width / CGFloat(mask.width)
            ZStack(alignment: .topLeading) {
                Color.black
                PhotoView(url: movie, time: media.time(ofFrame: frame)).allowsHitTesting(false)
                if let shown {
                    InstantPrint.developer.opacity(0.55)
                        .mask { Image(decorative: shown, scale: 1).resizable() }
                        .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
                Path { path in
                    for points in outlines + [stroke] where points.count > 1 {
                        path.addLines(points.map { CGPoint(x: rect.minX + $0.x * scale, y: rect.minY + $0.y * scale) })
                        if points != stroke { path.closeSubpath() }
                    }
                }.stroke(.white, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3]))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard canDraw, scale > 0 else { return }
                stroke.append(CGPoint(
                    x: min(max(0, (drag.location.x - rect.minX) / scale), CGFloat(mask.width)),
                    y: min(max(0, (drag.location.y - rect.minY) / scale), CGFloat(mask.height))
                ))
            }.onEnded { _ in
                draw(stroke)
                stroke = []
            })
        }
        .accessibilityLabel("Draw around the area on frame \(frame). \(mask.state(at: frame).rawValue).")
    }

    private var frameControls: some View {
        HStack {
            Stepper("Frame \(frame)", value: $frame, in: mask.frames.lowerBound ... (mask.frames.upperBound - 1))
                .monospacedDigit()
            Text(region?.state(at: frame).rawValue ?? "Prepared").bold()
            if let gap = mask.frames.first(where: { mask.state(at: $0) == .lost }) {
                Button("Go to lost frame \(gap)") { frame = gap }
            }
            Spacer()
            if region?.drawn[frame] != nil {
                Button("Clear this frame") { draw(nil, at: frame) }
            }
            if editing != nil, region?.state(at: frame) != .absent {
                Button("Out of view from here") { draw([], at: frame) }
                    .help("Until the next frame where you draw this area")
            }
            Button(work == nil ? "Follow" : "Following…") { follow() }
                .buttonStyle(PrintButtonStyle(kind: .primary)).fixedSize().disabled(!canFollow)
        }.disabled(work != nil)
    }

    private var approval: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Stepper("From \(approving.lowerBound)", value: Binding(
                    get: { approving.lowerBound }, set: { approving = $0 ..< max($0 + 1, approving.upperBound) }
                ), in: mask.frames.lowerBound ... (mask.frames.upperBound - 1))
                Stepper("to \(approving.upperBound - 1)", value: Binding(
                    get: { approving.upperBound - 1 }, set: { approving = min($0, approving.lowerBound) ..< ($0 + 1) }
                ), in: mask.frames.lowerBound ... (mask.frames.upperBound - 1))
                Button("Approve mask") { approve() }.disabled(mask.approval?.frames == approving)
                Spacer()
                Button("Save as PNGs…") { export() }.disabled(mask.approval == nil)
            }.monospacedDigit()
            if let approval = mask.approval, let least = approval.coverage.min(), let most = approval.coverage.max() {
                Text(
                    "Approved for frames \(Self.span(approval.frames)), covering \(Self.percent(least))–"
                        + "\(Self.percent(most)) of the picture. Any change clears this."
                )
            }
            Text("White is the part to change. Repair region still uses its own box, not this mask.")
                .foregroundStyle(.secondary)
        }.font(.callout).disabled(work != nil)
    }
}

private struct ShownFrame: Equatable {
    let mask: RepairMask
    let frame: Int
}

extension RepairMaskSheet {
    private static func span(_ frames: Range<Int>) -> String {
        "\(frames.lowerBound)–\(frames.upperBound - 1)"
    }

    private static func percent(_ share: Double) -> String {
        share.formatted(.percent.precision(.significantDigits(1 ... 2)))
    }

    private var region: RepairMaskRegion? {
        if let editing { return mask.protected.first { $0.id == editing } }
        return mask.prepared == nil ? mask.change : nil
    }

    private var canDraw: Bool {
        work == nil && region != nil
    }

    private var canFollow: Bool {
        ([mask.prepared == nil ? mask.change : nil].compactMap(\.self) + mask.protected)
            .contains { !$0.spans(in: mask.frames).isEmpty }
    }

    private var outlines: [[CGPoint]] {
        let regions = (mask.prepared == nil ? [mask.change] : []) + mask.protected
        return regions.compactMap { $0.outline(at: frame) }
    }

    private func move(to frame: Int) {
        self.frame = min(max(frame, mask.frames.lowerBound), mask.frames.upperBound - 1)
    }

    /// Every edit is saved at once. One that cannot be saved is not shown as made.
    private func edit(_ change: (inout RepairMask) -> Void) {
        var next = mask
        change(&next)
        keep(next)
    }

    private func keep(_ next: RepairMask) {
        do {
            try project.saveRepairMask(next, for: take, sceneID: sceneID)
            mask = next
            problem = nil
        } catch { problem = StudioSession.describe(error) }
    }

    private func draw(_ points: [CGPoint]) {
        guard canDraw else { return }
        let box = RepairMaskRegion.bounds(points)
        guard points.count > 2, box.width >= 4, box.height >= 4 else {
            problem = "Draw a line all the way around the area."
            return
        }
        draw(points, at: frame)
    }

    private func draw(_ points: [CGPoint]?, at frame: Int) {
        edit { mask in
            guard let editing else { return mask.change.draw(points, at: frame) }
            guard let index = mask.protected.firstIndex(where: { $0.id == editing }) else { return }
            mask.protected[index].draw(points, at: frame)
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        problem = nil
        work = Task {
            defer { work = nil }
            do { try await action() } catch is CancellationError {} catch { problem = StudioSession.describe(error) }
        }
    }

    private func follow() {
        run {
            let followed = try await RepairMaskTracker.follow(mask, movie: movie, media: media)
            try Task.checkCancellation()
            keep(followed)
        }
    }

    private func approve() {
        run {
            let approval = try await project.approval(of: mask, frames: approving, for: take, sceneID: sceneID)
            try Task.checkCancellation()
            edit { $0.approve(approval) }
        }
    }

    private func importPictures(whiteKeeps: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a folder with one picture for each frame from \(Self.span(mask.frames))."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            try keep(project.importRepairMask(files, whiteKeeps: whiteKeeps, into: mask, for: take, sceneID: sceneID))
        } catch { problem = StudioSession.describe(error) }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(takeName) mask"
        panel.message = "Save a folder of PNGs, white where the picture may change."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        run { try await project.exportRepairMask(mask, for: take, sceneID: sceneID, to: folder) }
    }

    private func show() {
        do {
            shown = try project.repairMaskPixels(mask, at: frame, for: take, sceneID: sceneID).flatMap(mask.overlay)
        } catch {
            shown = nil
            problem = StudioSession.describe(error)
        }
    }
}

/// Every marked frame at a glance: solid where the mask is known, hollow where it is not, a full bar where it is lost.
private struct RepairMaskTimeline: View {
    let mask: RepairMask
    @Binding var frame: Int

    var body: some View {
        GeometryReader { view in
            Canvas { context, size in
                let step = size.width / CGFloat(mask.frames.count)
                for (index, frame) in mask.frames.enumerated() {
                    let state = mask.state(at: frame)
                    let height = switch state {
                    case .lost: size.height
                    case .drawn: size.height * 0.75
                    case .followed, .absent: size.height * 0.4
                    case .waiting: size.height * 0.1
                    }
                    let rect = CGRect(
                        x: CGFloat(index) * step, y: size.height - height, width: max(1, step - 0.5), height: height
                    )
                    context.fill(Path(rect), with: .color(state == .lost ? InstantPrint.attentionText
                            : state == .waiting ? .secondary : InstantPrint.developer))
                }
                let x = (CGFloat(frame - mask.frames.lowerBound) + 0.5) * step
                context.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: size.height)), with: .color(.primary))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let index = Int(drag.location.x / max(1, view.size.width) * CGFloat(mask.frames.count))
                frame = min(max(mask.frames.lowerBound + index, mask.frames.lowerBound), mask.frames.upperBound - 1)
            })
        }
        .frame(height: 26)
        .accessibilityElement()
        .accessibilityLabel("Marked frames")
        .accessibilityValue("Frame \(frame), \(mask.state(at: frame).rawValue)")
        .accessibilityAdjustableAction { direction in
            let next = direction == .increment ? frame + 1 : frame - 1
            if mask.frames.contains(next) { frame = next }
        }
    }
}

struct RepairMaskButton: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let take: TakeRecord
    let takeName: String
    let marked: Range<Int>
    let opening: () -> Void
    @State private var opened: Opened?

    private struct Opened: Identifiable {
        let id = UUID()
        let mask: RepairMask
        let movie: URL
        let media: TakeMedia
        let marked: Range<Int>
    }

    var body: some View {
        Button("Track a mask…") {
            opening()
            do {
                guard let output = take.completedMovie, let media = output.media else { return }
                opened = try Opened(
                    mask: RepairMaskSheet.open(take, sceneID: sceneID, marked: marked, in: project),
                    movie: project.reviewMovieURL(output, sceneID: sceneID, shotID: take.shotID, takeID: take.id),
                    media: media, marked: marked
                )
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
        .help("Follow a garment or area through the marked frames on this Mac")
        .sheet(item: $opened) { opened in
            RepairMaskSheet(
                project: project, sceneID: sceneID, take: take, takeName: takeName,
                movie: opened.movie, media: opened.media, marked: opened.marked, mask: opened.mask
            )
        }
    }
}
