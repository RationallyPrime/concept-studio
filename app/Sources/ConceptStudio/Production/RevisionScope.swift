import ConceptCore
import PrevisCore
import SwiftUI

/// What an edit keeps, changes or cannot promise. Every line describes what the operation itself does. The model's
/// reading of a note can never add a promise here.
struct RevisionScope: Equatable {
    /// The things a director can ask to keep. The raw values are the words the note model answers with.
    enum Part: String, Decodable, CaseIterable {
        case picture, performance, sound, length
    }

    enum Verdict: String {
        case kept = "Kept"
        case changed = "Changes"
        case uncertain = "Check"
    }

    struct Row: Equatable {
        let part: Part
        let verdict: Verdict
        let detail: String
    }

    let rows: [Row]

    /// Things the director asked to keep that this edit does not.
    func conflicts(with keep: Set<Part>) -> [Part] {
        rows.filter { keep.contains($0.part) && $0.verdict != .kept }.map(\.part)
    }

    static func repair(
        _ operation: TakeRepair.Operation,
        frames: Range<Int>,
        media: TakeMedia,
        moving: Bool = false
    ) -> Self {
        let marks = "\(frames.lowerBound)–\(frames.upperBound - 1)"
        let all = frames == 0 ..< media.frameCount
        let others = operation.requiresFixedBox ? " The movie is re-encoded." :
            (all ? "" : " Every other frame is copied from this take.")
        let sound = Row(
            part: .sound, verdict: .kept,
            detail: media.audioTracks == 0 ? "This take has no sound." : "The take’s soundtrack is copied."
        )
        let length = Row(part: .length, verdict: .kept, detail: "Still \(media.frameCount) frames.")
        return switch operation {
        case .performance: .init(rows: [
                .init(
                    part: .picture,
                    verdict: .changed,
                    detail: "Only the box is redrawn in frames \(marks)." + others
                ),
                .init(
                    part: .performance,
                    verdict: .uncertain,
                    detail: "Check that the mouth follows the recording and the face stays recognisable."
                ),
                .init(
                    part: .sound,
                    verdict: .changed,
                    detail: "The line replaces all sound between the marks, followed by silence if shorter."
                ),
                length,
            ])
        case .region, .reframe: .init(rows: [
                .init(
                    part: .picture, verdict: .kept,
                    detail: moving ? "Only the approved mask in frames \(marks) is redrawn." + others :
                        "Everything outside the box. The box is redrawn in frames \(marks)." + others
                ),
                .init(
                    part: .performance, verdict: .uncertain,
                    detail: moving ? "Check the new movement at each edge of the moving mask." :
                        "Movement inside the box is generated again. The box stays still, so look for anything "
                        + "that leaves it."
                ),
                sound, length,
            ])
        case .span: .init(rows: [
                .init(
                    part: .picture, verdict: .changed, detail: "The whole frame is redrawn in frames \(marks)." + others
                ),
                .init(part: .performance, verdict: .changed, detail: "Acting and camera are generated again there."),
                sound, length,
            ])
        case .dialogue: .init(rows: [
                .init(part: .picture, verdict: .kept, detail: "Every frame is copied."),
                .init(
                    part: .performance, verdict: .uncertain,
                    detail: "Lips keep their old movement, so they may not match the new line."
                ),
                .init(
                    part: .sound, verdict: .changed,
                    detail: "The recording replaces the whole mix in frames \(marks), music and effects included."
                ),
                length,
            ])
        }
    }

    static let pause = Self(rows: [
        .init(part: .picture, verdict: .kept, detail: "Nothing is generated. The cut shows more of the same takes."),
        .init(
            part: .performance, verdict: .uncertain,
            detail: "The restored frames were trimmed before. Watch what happens in them."
        ),
        .init(
            part: .sound, verdict: .uncertain,
            detail: "The restored frames bring their own sound. Listen for extra speech."
        ),
        .init(
            part: .length, verdict: .changed, detail: "The scene runs half a second longer. Everything after it moves."
        ),
    ])

    /// `playing` and `now` count frames.
    static func trim(playing frames: Int, now: Int) -> Self {
        .init(rows: [
            .init(part: .picture, verdict: .kept, detail: "Nothing is generated. The take stays whole."),
            .init(part: .performance, verdict: .kept, detail: "The same performance, starting or ending elsewhere."),
            .init(part: .sound, verdict: .changed, detail: "The shot’s sound starts and ends with its picture."),
            frames == now ? .init(part: .length, verdict: .kept, detail: "Still \(now) frames.") : .init(
                part: .length, verdict: .changed,
                detail: "The shot plays \(frames) frames instead of \(now). Everything after it moves."
            ),
        ])
    }

    static let crop = Self(rows: [
        .init(
            part: .picture, verdict: .changed,
            detail: "The cut shows part of the picture, enlarged to fill the frame. The take stays whole."
        ),
        .init(part: .performance, verdict: .kept, detail: "The same performance, closer."),
        .init(part: .sound, verdict: .kept, detail: "The sound is the same."),
        .init(part: .length, verdict: .kept, detail: "The shot is as long as before."),
    ])

    static let newTake = Self(rows: [
        .init(part: .picture, verdict: .changed, detail: "Everything is generated again."),
        .init(part: .performance, verdict: .changed, detail: "Acting, movement and camera are new."),
        .init(part: .sound, verdict: .changed, detail: "Voices, music and effects are new."),
        .init(part: .length, verdict: .kept, detail: "The shot keeps its length setting."),
    ])
}

struct RevisionScopeView: View {
    let scope: RevisionScope
    var keep: Set<RevisionScope.Part> = []

    var body: some View {
        let conflicts = scope.conflicts(with: keep)
        VStack(alignment: .leading, spacing: 5) {
            ForEach(scope.rows, id: \.part) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: row.verdict.symbol).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(row.part.rawValue.capitalized) · \(row.verdict.rawValue)").bold()
                        Text(row.detail)
                        if conflicts.contains(row.part) {
                            Text("You asked to keep this.").bold().foregroundStyle(InstantPrint.attentionText)
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
        }.font(.caption)
    }
}

private extension RevisionScope.Verdict {
    var symbol: String {
        switch self {
        case .kept: "checkmark.circle"
        case .changed: "arrow.triangle.2.circlepath"
        case .uncertain: "questionmark.circle"
        }
    }
}

/// The repair box on top of a source frame.
struct RepairRegionOutline: View {
    let region: RepairRegion

    var body: some View {
        GeometryReader { view in
            let rect = region.rect(in: view.size)
            Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2)
                .frame(width: rect.width, height: rect.height).offset(x: rect.minX, y: rect.minY)
        }
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("Repair area \(region.width) by \(region.height) pixels")
    }
}

extension TakeRepair {
    static let priceBasis = "Review files and the maximum execution cost before sending a repair to RunPod Serverless."

    /// Why this model's takes can't have the repair.
    static func modelIssue(_ operation: Operation, _ model: ShotRenderModel?) -> String? {
        guard model == .ltx25, operation != .performance else { return nil }
        return "This repair needs an H3 take. Perform line works on LTX-2.5 takes too."
    }

    /// Why this take can't have the repair at these marks, checked by the repair itself. The box comes later.
    @MainActor static func issue(_ operation: Operation, of take: TakeRecord, frames: Range<Int>) -> String? {
        if let issue = modelIssue(operation, take.request.renderModel) { return issue }
        guard let output = take.completedMovie, let media = output.media else {
            return "Choose a delivered take to repair."
        }
        // A mouth has room for the eyes above it.
        let top = operation == .performance ? media.height / 2 : 0
        let box = RepairRegion(
            sourceWidth: media.width, sourceHeight: media.height, x: 0, y: top,
            width: media.width, height: media.height - top
        )
        do {
            _ = try TakeRepair(
                operation: operation, frames: frames, output: output, change: "Check",
                region: operation.needsBox ? box : nil
            )
            return nil
        } catch { return StudioSession.describe(error) }
    }
}
