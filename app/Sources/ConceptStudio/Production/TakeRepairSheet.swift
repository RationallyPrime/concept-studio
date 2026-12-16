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
    /// Confirms the source is still the one the caller proposed this repair for.
    var checkSource: () throws -> Void = {}
    /// A pause from the same note, kept with the repair until it is delivered.
    var next: String?
    @Environment(\.dismiss) private var dismiss
    @State var change = ""
    @State var region: RepairRegion?
    @State private var approved: RepairMask.Approval?
    @State private var followMask = false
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
                    if let approved {
                        if approved.frames == frames {
                            Toggle("Use the approved moving mask", isOn: $followMask)
                        } else {
                            Text(
                                "Mark \(approved.frames.lowerBound)–\(approved.frames.upperBound - 1) for this mask."
                            )
                            .font(.callout)
                        }
                    }
                    if !followMask {
                        Text("Drag around the repair. Leave a little room inside the box for the edges to blend.")
                        maskEditor(url: url, media: media)
                        if let region { Text(regionDescription(region)).monospacedDigit() }
                    }
                }
                TextField(
                    operation == .dialogue ? "Replacement dialogue line" : "Corrected scene prompt",
                    text: $change,
                    axis: .vertical
                )
                .lineLimit(2 ... 4).textFieldStyle(.roundedBorder)
                if operation == .dialogue {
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
            let repairing = retry?.repair?.operation ?? operation
            if let media = parent.playableOutput?.media {
                RevisionScopeView(scope: .repair(repairing, frames: frames, media: media, moving: moving != nil))
            }
            if quote == nil, moving != nil {
                Text("Moving repairs need a managed render pod with mask verification.").font(.callout)
            } else {
                Text(TakeRepair.priceBasis(
                    attempts: attempts, parent: parent, operation: repairing, frames: frames, quote: quote
                )).font(.callout)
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
                    if moving == nil {
                        ServerlessPostButton(
                            session: session, project: project, sceneID: sceneID, freeze: freezeChild,
                            collected: { queued($0); dismiss() }
                        ).disabled(!canQueue)
                    }
                    Button("Open Compute") { dismiss(); openCompute() }
                }
            }
        }
        .padding(22).frame(width: 550)
        .environment(\.colorScheme, .light)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .task {
            guard retry == nil else { return }
            do {
                approved = try project.repairMask(for: parent, sceneID: sceneID)?.approval
            } catch { failure = StudioSession.describe(error) }
        }
    }

    private var moving: RepairMask.Approval? {
        if let retry { return retry.repair?.movingMask }
        return operation == .region && followMask ? approved : nil
    }

    private var canQueue: Bool {
        if submitting { return false }
        if retry != nil { return true }
        return !change.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !frames.isEmpty
            && (operation != .region || (followMask ? moving != nil : region != nil)) &&
            (operation != .dialogue || recording != nil)
    }

    private func regionDescription(_ region: RepairRegion) -> String {
        let size = "Source pixels \(region.x), \(region.y) · \(region.width) × \(region.height)"
        return region.featherPixels.map { size + " · Feather \($0) px" } ?? size
    }

    @ViewBuilder private func maskEditor(url: URL, media: TakeMedia) -> some View {
        GeometryReader { view in
            ZStack(alignment: .topLeading) {
                Color.black
                PhotoView(url: url, time: media.time(ofFrame: frames.lowerBound)).allowsHitTesting(false)
                if let region { RepairRegionOutline(region: region) }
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
        if session.advancedUser, let box = region, box.maximumFeather > 0 {
            HStack {
                Stepper("Feather \(box.feather) px inside the box", value: Binding(
                    get: { box.feather }, set: { region?.featherPixels = $0 }
                ), in: 0 ... box.maximumFeather)
                Button("Automatic") { region?.featherPixels = nil }
                    .disabled(box.featherPixels == nil)
            }
            .help("Blend only inside the selected area. Zero gives a hard edge. Picture borders stay solid.")
        }
    }

    private func freezeChild() async throws -> TakeRecord {
        try checkSource()
        if let retry { return try await project.retryRepair(retry, sceneID: sceneID) }
        return try await project.freezeRepair(
            parentID: parent.id, sceneID: sceneID, shotID: parent.shotID,
            operation: operation, frames: frames, change: change,
            region: operation == .region && !followMask ? region : nil, recording: recording,
            next: next, movingMask: moving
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
