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
    /// Confirms the source is still the one the caller proposed this repair for.
    var checkSource: () throws -> Void = {}
    /// A pause from the same note, kept with the repair until it is delivered.
    var next: String?
    /// The rest of that note, kept with the repair too.
    var later: String?
    @Environment(\.dismiss) private var dismiss
    @State var change = ""
    @State var region: RepairRegion?
    @State private var approved: RepairMask.Approval?
    @State private var followMask = false
    @State private var recording: URL?
    @State private var approvedVoiceDigest: String?
    @State private var failure: String?

    var body: some View {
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
                }.pickerStyle(.menu)
                if operation.needsBox, let output = parent.playableOutput, let media = output.media,
                   let url = try? project.reviewMovieURL(
                       output,
                       sceneID: sceneID,
                       shotID: parent.shotID,
                       takeID: parent.id
                   ) {
                    if operation == .region, let approved {
                        if approved.frames == frames {
                            Toggle("Use the approved moving mask", isOn: $followMask)
                        } else {
                            Text(
                                "Mark \(approved.frames.lowerBound)–\(approved.frames.upperBound - 1) for this mask."
                            )
                            .font(.callout)
                        }
                    }
                    if moving == nil {
                        if operation.requiresFixedBox {
                            Text(operation == .performance ?
                                "Box both cheeks, mouth and chin. Leave the eyes above the box." :
                                "Include the object and anything touching it.")
                                .font(.callout)
                        }
                        Text("Drag around the repair. Leave a little room inside the box for the edges to blend.")
                        maskEditor(url: url, media: media)
                        if let region { Text(regionDescription(region)).monospacedDigit() }
                    }
                }
                TextField(
                    operation.needsRecording ? "Replacement dialogue line" : "Corrected scene prompt",
                    text: $change,
                    axis: .vertical
                )
                .lineLimit(2 ... 4).textFieldStyle(.roundedBorder)
                if operation.needsRecording {
                    Menu("Use an approved performance") {
                        ForEach(project.assets) { asset in
                            if let voice = asset.voiceCasting?.approvedRecording {
                                Button(asset.name) {
                                    do {
                                        recording = try voice.verifiedSource(in: project.directory)
                                        approvedVoiceDigest = voice.sha256
                                        change = voice.lines.joined(separator: " ")
                                    } catch { failure = error.localizedDescription }
                                }
                            }
                        }
                    }.disabled(!project.assets.contains { $0.voiceCasting?.approvedRecording != nil })
                    Button(recording?.lastPathComponent ?? "Choose replacement WAV…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.wav]
                        if panel.runModal() == .OK { recording = panel.url; approvedVoiceDigest = nil }
                    }
                    Text("Mono or stereo PCM WAV · up to \(frames.count) frames "
                        + "(\(Self.seconds(frames.count)) s). A shorter recording ends in silence.")
                        .font(.caption)
                }
            }
            Divider()
            let repairing = retry?.repair?.operation ?? operation
            if let media = parent.playableOutput?.media {
                RevisionScopeView(scope: .repair(repairing, frames: frames, media: media, moving: moving != nil))
            }
            Text(TakeRepair.priceBasis)
                .font(.callout)
            if let failure {
                FailureNotice(failure)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                ServerlessPostButton(
                    session: session, project: project, sceneID: sceneID, freeze: freezeChild,
                    collected: { queued($0); dismiss() }, title: "Review repair…"
                ).disabled(!canQueue)
            }
        }
        .padding(22).frame(width: 550)
        .environment(\.colorScheme, .light)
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

    private static func seconds(_ frames: Int) -> String {
        FrameGrid.time(ofFrame: frames).formatted(.number.precision(.fractionLength(0 ... 2)))
    }

    private var canQueue: Bool {
        if retry != nil { return true }
        return !change.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !frames.isEmpty
            && (!operation.needsBox || (operation == .region && followMask ? moving != nil : region != nil)) &&
            (!operation.needsRecording || recording != nil)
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
        var child = try await project.freezeRepair(
            parentID: parent.id, sceneID: sceneID, shotID: parent.shotID,
            operation: operation, frames: frames, change: change,
            region: operation.needsBox && moving == nil ? region : nil,
            recording: operation.needsRecording ? recording : nil,
            next: next, approvedVoiceDigest: approvedVoiceDigest, movingMask: moving
        )
        child.repair?.later = later
        return child
    }
}
