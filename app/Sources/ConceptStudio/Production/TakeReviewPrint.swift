import AVKit
import ConceptCore
import SwiftUI

struct TakeChosenMark: View {
    var labelAtTop = false
    var body: some View {
        ZStack(alignment: labelAtTop ? .topTrailing : .bottomTrailing) {
            GeometryReader { geometry in
                Path { path in
                    let w = geometry.size.width, h = geometry.size.height
                    path.move(to: CGPoint(x: w * 0.08, y: h * 0.1))
                    path.addQuadCurve(
                        to: CGPoint(x: w * 0.97, y: h * 0.05),
                        control: CGPoint(x: w * 0.4, y: -h * 0.09)
                    )
                    path.addQuadCurve(
                        to: CGPoint(x: w * 0.92, y: h * 0.98),
                        control: CGPoint(x: w * 1.05, y: h * 0.45)
                    )
                    path.addQuadCurve(
                        to: CGPoint(x: w * 0.03, y: h * 0.92),
                        control: CGPoint(x: w * 0.45, y: h * 1.03)
                    )
                    path.addQuadCurve(
                        to: CGPoint(x: w * 0.13, y: h * 0.06),
                        control: CGPoint(x: -w * 0.05, y: h * 0.4)
                    )
                }.stroke(InstantPrint.developer, style: .init(lineWidth: 2.5, lineCap: .round))
            }
            Text("Chosen").font(.system(size: 18, weight: .bold, design: .serif).italic())
                .foregroundStyle(InstantPrint.developerButton).rotationEffect(.degrees(-6))
                .padding(.horizontal, 12).padding(.bottom, 6)
        }
        .allowsHitTesting(false)
        .accessibilityLabel("Chosen")
    }
}

/// No independent playback controls. Scrubbing, stepping and starting belong to the shared shot clock.
struct TakeReviewPicture: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context _: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context _: Context) {
        view.player = player
    }
}

struct TakeSettingsDetails: View {
    let take: TakeRecord
    let projectDirectory: URL
    let advanced: Bool

    private var visibleControls: [String: JSONValue] {
        let controls = take.request.controls
        return controls.filter { key, value in
            let section = ShotFieldSection(id: key)
            if section == .hidden { return false }
            if key == "49.preset", value.stringValue == "Custom" { return advanced }
            return advanced || section == .basic
        }
    }

    var body: some View {
        let controls = visibleControls
        return Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
            row("Model", (take.request.renderModel ?? .h3).title)
            ForEach((take.execution.modelRevisions ?? [:]).keys.sorted(), id: \.self) { name in
                row(name, take.execution.modelRevisions?[name] ?? "")
            }
            if let digest = take.refinementSourceDigest {
                row("Pass", take.displayRecipe)
                row("Parent take", take.parentTakeID?.uuidString ?? "")
                row("Parent SHA-256", digest)
            } else {
                row("Recipe", take.displayRecipe)
            }
            if let name = take.runName, !name.isEmpty { row("Run Name", name) }
            if let number = take.runNumber { row("Run Number", String(number)) }
            if let reveal = take.reveal {
                row("Blockout reveal", "Frame \(reveal.original) → \(reveal.selected)")
                row("Rehearsed frames", reveal.alternatives.map(String.init).joined(separator: ", "))
            }
            if let repair = take.repair {
                row("Repair", repair.title)
                row("Parent take", take.parentTakeID?.uuidString ?? "")
                row("Marked frames", "\(repair.frames.lowerBound)–\(repair.frames.upperBound - 1)")
                row("Parent SHA-256", repair.sourceDigest)
                if let region = repair.region {
                    row("Region", "\(region.x), \(region.y) · \(region.width) × \(region.height) source pixels")
                }
            } else { row("Stage", take.request.stage.rawValue) }
            if advanced {
                let visible: Set<H3CockpitGraph.Branch> = [
                    .startFrame,
                    .endFrame,
                    .controlVideo,
                    .sparseAttention, .flexAttention, .sageAttention, .int8Backend,
                    .feta,
                    .nag,
                    .manualPrompts,
                    .reference1,
                    .reference2,
                    .reference3,
                    .reference4,
                    .externalAudio,
                ]
                row(
                    "Branches",
                    take.request.branches.intersection(visible).map(\.rawValue).sorted().joined(separator: ", ")
                )
            }
            if let seconds = take.request.requestedSeconds {
                row("Requested duration", "\(seconds.formatted()) s")
            }
            row("Number of takes", String(take.request.batchCount))
            if advanced {
                row("Seed behavior", take.request.seedPolicy == .fixed ? "Fixed" : "Independent random seed")
                row("Seed", String(take.request.seed))
            }
            if take.execution.renderEndpoint != nil {
                row("RunPod delay", seconds(take.cost.serverlessDelayMS))
                row("RunPod execution", seconds(take.cost.serverlessExecutionMS))
                if let timing = take.execution.workerTiming {
                    row("Worker · preparing inputs and weights", "\(timing.stage.formatted()) s")
                    row("Worker · render including ComfyUI startup", "\(timing.render.formatted()) s")
                    row("Worker · streaming the result", "\(timing.stream.formatted()) s")
                }
                if let start = take.execution.submittedAt, let end = take.execution.deliveredAt, end >= start {
                    row("Submission to delivery on this Mac", "\(end.timeIntervalSince(start).formatted()) s")
                }
            }
            if let rate = take.cost.approvedHourlyRate {
                row("Approved GPU rate", rate.formatted(.currency(code: take.cost.currency)) + "/hr")
            }
            if let cost = take.cost.gpuCost {
                row("Estimated execution cost", cost.formatted(.currency(code: take.cost.currency)))
            }
            row("Cost basis", take.cost.basis)
            row("Frames", "\(take.request.expectedFrameCount) at \(take.request.fps) fps")
            row("Prompt", take.request.reviewedPrompt)
            if !take.request.blockoutMarks.isEmpty {
                row("Blockout marks", take.request.blockoutMarks.map(String.init).joined(separator: ", "))
            }
            if !take.request.stillGuideFrames.isEmpty {
                row("Still guides", take.request.stillGuideFrames.map(String.init).joined(separator: ", "))
            }
            ForEach(take.request.beats.indices, id: \.self) { index in
                let beat = take.request.beats[index]
                row("Beat \(index + 1) · \(beat.frameCount) frames", beat.text)
                if let windows = take.request.refPackWindows, windows.indices.contains(index) {
                    let window = windows[index]
                    let labels = window.labels.isEmpty ? "No references" : window.labels.joined(separator: ", ")
                    row("Window references", labels)
                    row(
                        "Window tokens",
                        "\(window.targetTokens) output · \(window.referenceTokens) references"
                    )
                }
            }
            ForEach(take.request.routes) { route in
                row(route.slug, [
                    route.method.title,
                    route.buildID, route.runID,
                    route.checkpoint.map(ShotRoute.checkpointTitle),
                    advanced && route.method == .adapter ? "Strength \(route.strength)" : nil,
                ].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · "))
            }
            ForEach(take.inputs.indices, id: \.self) { index in
                let input = take.inputs[index]
                row(
                    "\(input.slot) · \(input.role)",
                    (input.role == "adapter" ? [input.digest] : [
                        input.sourceID,
                        input.retainedPath,
                        input.stagedName,
                        input.digest,
                    ])
                    .compactMap(\.self).joined(separator: "\n")
                )
            }
            if let path = take.request.submittedPath {
                GridRow {
                    Text("Submitted graph").foregroundStyle(.secondary)
                    Button("Reveal submitted.json") {
                        NSWorkspace.shared.activateFileViewerSelecting([projectDirectory.appendingPathComponent(path)])
                    }
                }
                if let digest = take.request.submittedDigest { row("Graph SHA-256", digest) }
            }
            ForEach(controls.keys.sorted(), id: \.self) { key in
                if let value = controls[key] {
                    row(take.request.labels[key] ?? key, value.stringValue ?? value.pythonDumps())
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func seconds(_ milliseconds: Int?) -> String {
        guard let milliseconds else { return "Not reported" }
        return "\((Double(milliseconds) / 1000).formatted()) s"
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct TakeReviewMarks: View {
    let clock: TakeReviewClock
    var cues: [TakeCue] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geo in
                let frames = CGFloat(clock.frameCount), width = geo.size.width
                let start = CGFloat(clock.marked.lowerBound) / frames * width
                let end = CGFloat(clock.marked.upperBound) / frames * width
                ZStack(alignment: .leading) {
                    if let reel = clock.reels.first(where: { $0.id == clock.selected }) {
                        let cells = max(1, Int(width / 52))
                        HStack(spacing: 1) {
                            ForEach(0 ..< cells, id: \.self) { index in
                                let frame = min(clock.frameCount - 1, (2 * index + 1) * clock.frameCount / (2 * cells))
                                if let url = reel.url, let time = reel.timing.presentationTime(at: frame) {
                                    PhotoView(url: url, fill: true, time: time).clipped()
                                } else { Color.black }
                            }
                        }.allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Color.clear.contentShape(Rectangle())
                        .gesture(drag(width: width) { clock.scrub(to: $0) })
                    Rectangle().fill(InstantPrint.developer.opacity(0.23))
                        .overlay { Rectangle().strokeBorder(InstantPrint.developer) }
                        .frame(width: end - start).offset(x: start)
                        .allowsHitTesting(false)
                    ForEach(cues, id: \.self) { cue in
                        // Short, so a cue never reads as the playhead.
                        Rectangle().fill(InstantPrint.attention)
                            .frame(width: cue == clock.cue ? 4 : 2, height: 12).frame(
                                maxHeight: .infinity,
                                alignment: .top
                            )
                            .offset(x: (CGFloat(cue.frame) + 0.5) / frames * width)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                    Rectangle().fill(.white).frame(width: 2)
                        .offset(x: max(0, (CGFloat(clock.frame) + 0.5) / frames * width - 1))
                        .allowsHitTesting(false)
                    handle("I", x: start, width: width) { clock.markIn(at: $0) }
                    handle("O", x: end - 18, width: width) { clock.markOut(at: $0) }
                }.coordinateSpace(name: "reviewSpan")
            }
            .frame(height: 36)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Shot time").accessibilityValue("Frame \(clock.frame)")
            .accessibilityAdjustableAction { clock.step($0 == .increment ? 1 : -1) }
        }
    }

    private func handle(_ title: String, x: CGFloat, width: CGFloat, apply: @escaping (Int) -> Void) -> some View {
        Text(title).font(.caption.bold())
            .frame(width: 18, height: 20).background(InstantPrint.developerButton, in: Capsule())
            .padding(.vertical, 3).contentShape(Rectangle())
            .gesture(drag(width: width, apply: apply)).offset(x: min(max(0, x), max(0, width - 18)))
            .accessibilityLabel(title == "I" ? "Mark in" : "Mark out")
            .accessibilityAdjustableAction { direction in
                let frame = title == "I" ? clock.marked.lowerBound : clock.marked.upperBound - 1
                apply(frame + (direction == .increment ? 1 : -1))
            }
    }

    private func drag(width: CGFloat, apply: @escaping (Int) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("reviewSpan")).onChanged {
            apply(Int(($0.location.x / max(width, 1) * CGFloat(clock.frameCount)).rounded(.down)))
        }
    }
}
