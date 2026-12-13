import PrevisCore
import SwiftUI
import UniformTypeIdentifiers

struct TakeRepairSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let parent: TakeRecord
    let frames: Range<Int>
    let retry: TakeRecord?
    @Binding var operation: TakeRepair.Operation
    let attempts: [TakeRecord]
    let queued: (UUID) -> Void
    let openCompute: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State var change = ""
    @State var region: RepairRegion?
    @State private var recording: URL?
    @State private var submitting = false
    @State private var failure: String?

    var body: some View {
        let quote = ProductionOperationQuote(rental: session.compute.rental)
        VStack(alignment: .leading, spacing: 14) {
            Text(retry == nil ? "Repair this take" : "Retry repair").font(.title2.bold())
            Text("Shot frames \(frames.lowerBound)–\(frames.upperBound - 1) · seed \(parent.request.seed)")
                .monospacedDigit()
            if let saved = retry?.repair {
                Text(saved.title).font(.headline)
                Text(saved.change)
                if let region = saved.region { Text(regionDescription(region)) }
            } else {
                Picker("Repair", selection: $operation) {
                    ForEach(TakeRepair.Operation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if operation == .region, let output = parent.playableOutput, let media = output.media,
                   let url = try? project.reviewMovieURL(
                       output,
                       sceneID: sceneID,
                       shotID: parent.shotID,
                       takeID: parent.id
                   ) {
                    Text("Drag around the repair. Leave a little room inside the box for the edges to blend.")
                    maskEditor(url: url, media: media)
                    if let region { Text(regionDescription(region)).monospacedDigit() }
                }
                TextField(
                    operation == .dialogue ? "Replacement dialogue line" : "Corrected scene prompt",
                    text: $change,
                    axis: .vertical
                )
                .lineLimit(2 ... 4).textFieldStyle(.roundedBorder)
                if operation == .dialogue {
                    Text("The recording replaces the entire mix inside the marks. Picture timing stays the same.")
                    Button(recording?.lastPathComponent ?? "Choose replacement WAV…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.wav]
                        if panel.runModal() == .OK { recording = panel.url }
                    }
                    Text("Mono or stereo PCM · \(frames.count) frames at \(FrameGrid.fps) fps.")
                        .font(.caption)
                }
            }
            Divider()
            if let quote {
                let estimate = TakeRepair.estimate(
                    attempts: attempts,
                    parent: parent,
                    operation: retry?.repair?.operation ?? operation,
                    frames: frames,
                    quote: quote
                )
                if let estimate {
                    Text(estimate.description(for: "this span", sample: estimate.samples == 1 ? "repair" : "repairs"))
                        .font(.callout)
                    Text("GPU spending ceiling \(StudioMoney.format(quote.budget)), including spend so far.")
                        .font(.callout)
                } else { Text(quote.description).font(.callout) }
            } else {
                Text("Review a single serverless repair or approve a render pod in Compute.").font(.callout)
            }
            if let failure {
                Text(failure).foregroundStyle(InstantPrint.attentionText).textSelection(.enabled)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let quote {
                    Button(submitting ? "Checking repair…" : "Queue repair") { submit(quote) }
                        .buttonStyle(PrintButtonStyle(kind: .primary))
                        .disabled(!canQueue)
                } else {
                    ServerlessPostButton(
                        session: session, project: project, sceneID: sceneID, freeze: freezeChild,
                        collected: { queued($0); dismiss() }
                    ).disabled(!canQueue)
                    Button("Open Compute") { dismiss(); openCompute() }
                }
            }
        }
        .padding(22).frame(width: 550)
        .environment(\.colorScheme, .light)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
    }

    private var canQueue: Bool {
        if submitting { return false }
        if retry != nil { return true }
        return !change.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !frames.isEmpty
            && (operation != .region || region != nil) && (operation != .dialogue || recording != nil)
    }

    private func regionDescription(_ region: RepairRegion) -> String {
        "Source pixels \(region.x), \(region.y) · \(region.width) × \(region.height)"
    }

    private func maskEditor(url: URL, media: TakeMedia) -> some View {
        GeometryReader { view in
            ZStack(alignment: .topLeading) {
                Color.black
                PhotoView(url: url, time: TakeReviewTiming.shotTime(frames.lowerBound)).allowsHitTesting(false)
                if let region {
                    let rect = region.rect(in: view.size)
                    Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2)
                        .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                region = RepairRegion.selection(
                    from: drag.startLocation,
                    to: drag.location,
                    in: view.size,
                    width: media.width,
                    height: media.height
                )
            })
        }.frame(height: 168).accessibilityLabel("Draw repair region on the source frame")
    }

    private func freezeChild() async throws -> TakeRecord {
        if let retry { return try await project.retryRepair(retry, sceneID: sceneID) }
        return try await project.freezeRepair(
            parentID: parent.id, sceneID: sceneID, shotID: parent.shotID,
            operation: operation, frames: frames, change: change,
            region: operation == .region ? region : nil, recording: recording
        )
    }

    private func submit(_ quote: ProductionOperationQuote) {
        guard canQueue else { return }
        submitting = true
        Task { @MainActor in
            defer { submitting = false }
            do {
                let child = try await freezeChild()
                try await session.queueProductionOperation(child, sceneID: sceneID, in: project, quote: quote)
                queued(child.id)
                dismiss()
            } catch { failure = StudioSession.describe(error) }
        }
    }
}
