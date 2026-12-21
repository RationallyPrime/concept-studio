import PrevisCore
import ShotsMedia
import SwiftUI

extension SceneEdit {
    @discardableResult
    mutating func append(shotID: ShotID) -> UUID {
        let placement = Placement(placementID: UUID(), shotID: shotID)
        placements.append(placement)
        return placement.placementID
    }

    /// A shot's first placement takes its Blockout order and edit length. After that Edit owns both, so a shot that
    /// is already placed goes in again at the end, at full length. `media` is the chosen take, if there is one.
    mutating func place(_ shotID: ShotID, in scene: PrevisScene, media: TakeMedia?) -> UUID {
        guard !placements.contains(where: { $0.shotID == shotID }),
              let position = scene.shots.firstIndex(where: { $0.id == shotID }) else { return append(shotID: shotID) }
        let earlier = Set(scene.shots[..<position].map(\.id))
        let index = placements.lastIndex { earlier.contains($0.shotID) }.map { $0 + 1 } ?? 0
        let placement = Placement(
            placementID: UUID(), shotID: shotID, outFrameExclusive: scene.shots[position].editOutFrame(in: media)
        )
        placements.insert(placement, at: index)
        return placement.placementID
    }

    mutating func repeatPlacement(_ id: UUID) -> UUID? {
        guard let index = placements.firstIndex(where: { $0.placementID == id }) else { return nil }
        let source = placements[index]
        let copy = Placement(
            placementID: UUID(), shotID: source.shotID,
            inFrame: source.inFrame, outFrameExclusive: source.outFrameExclusive, finishSettings: source.finishSettings,
            bypassSceneFinish: source.bypassSceneFinish, crop: source.crop
        )
        placements.insert(copy, at: index + 1)
        return copy.placementID
    }

    mutating func move(_ id: UUID, to index: Int) {
        guard placements.indices.contains(index),
              let original = placements.firstIndex(where: { $0.placementID == id }) else { return }
        let placement = placements.remove(at: original)
        placements.insert(placement, at: index)
    }

    mutating func trim(_ id: UUID, first: Int, last: Int, frameCount: Int) throws {
        guard let index = placements.firstIndex(where: { $0.placementID == id }),
              first >= 0, last >= first, last < frameCount else {
            throw StudioError.message("Choose an ordered pair of frames inside this placement’s source.")
        }
        placements[index].inFrame = first == 0 ? nil : first
        placements[index].outFrameExclusive = last + 1 == frameCount ? nil : last + 1
    }
}

private extension Shot {
    /// Where the Blockout edit length falls in the take's own frames, or in the plan's without a take. Nil when
    /// nothing is cut. A take can have another frame rate or be shorter than the plan.
    func editOutFrame(in media: TakeMedia?) -> Int? {
        guard let length = editFrameCount, length > 0, length < frameCount else { return nil }
        guard let media, let start = media.presentationTimes.first else { return length }
        // Half a millisecond allows for times rounded by the movie file.
        let end = start + Double(length) / Double(FrameGrid.fps) - 0.0005
        let kept = max(1, media.presentationTimes.count { $0 < end })
        return kept < media.frameCount ? kept : nil
    }
}

struct ScenePlacementCard: View {
    let item: SceneCut.Placement
    let ordinal: Int
    let selected: Bool
    let width: CGFloat
    let planned: Bool
    let playing: Bool
    let takeCount: Int?
    var board: SceneBoard?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let url = item.url {
                    PhotoView(url: url, fill: true, time: item.range.start).accessibilityHidden(true)
                } else if let board {
                    Color.clear.overlay {
                        Image(decorative: board.image, scale: 1).resizable().scaledToFill()
                    }
                    .clipped().pictureMark(board.file)
                    .overlay(alignment: .topLeading) {
                        Text(planned ? "Planned" : "Storyboard").font(.caption).padding(.horizontal, 4)
                            .background(InstantPrint.paper)
                    }
                    .overlay { Rectangle().strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4, 2])) }
                } else {
                    Text(planned ? "Planned" : "Storyboard").font(.caption)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay { Rectangle().strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4, 2])) }
                }
            }.frame(width: max(1, width - 10), height: 110).clipped()
            Text("\(ordinal)  \(item.name)").font(.caption.weight(.semibold)).lineLimit(1)
            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(InstantPrint.inkSecondary)
                .lineLimit(1)
        }
        .foregroundStyle(InstantPrint.ink)
        .padding(5).frame(width: width, alignment: .leading)
        .background(InstantPrint.paper)
        .overlay {
            Rectangle().strokeBorder(selected ? InstantPrint.developer : InstantPrint.rule, lineWidth: selected ? 2 : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var detail: String {
        if item.url != nil { return SceneCutViewer.timestamp(item.duration) + (playing ? " · playing" : "") }
        if item
            .issue ==
            "No chosen take." { return planned ? (takeCount == 0 ? "No takes yet" : "No chosen take") : "Not planned" }
        return "Media unavailable"
    }
}

struct SceneTrimControls: View {
    let placement: SceneCut.Placement
    let save: (Int, Int) -> Void
    @State private var first: String
    @State private var last: String

    init(placement: SceneCut.Placement, save: @escaping (Int, Int) -> Void) {
        self.placement = placement
        self.save = save
        _first = State(initialValue: String(placement.inFrame))
        _last = State(initialValue: String(placement.outFrameExclusive - 1))
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
            boundary("First frame", text: $first, limits: 0 ... validLast)
            boundary("Last frame", text: $last, limits: validFirst ... (placement.frameCount - 1))
        }
        HStack {
            Text("Source frames 0–\(placement.frameCount - 1), both ends included.")
                .foregroundStyle(.secondary).font(.caption)
            Spacer()
            Button("Apply trim") { commit() }.disabled(!valid || !changed)
        }
    }

    private var validLast: Int {
        min(max(Int(last) ?? 0, 0), placement.frameCount - 1)
    }

    private var validFirst: Int {
        min(max(Int(first) ?? 0, 0), placement.frameCount - 1)
    }

    private var valid: Bool {
        guard let first = Int(first), let last = Int(last) else { return false }
        return first >= 0 && first <= last && last < placement.frameCount
    }

    private var changed: Bool {
        Int(first) != placement.inFrame || Int(last) != placement.outFrameExclusive - 1
    }

    private func boundary(_ title: String, text: Binding<String>, limits: ClosedRange<Int>) -> some View {
        GridRow {
            Text(title).font(.callout)
            TextField(title, text: text).labelsHidden().frame(width: 60).monospacedDigit().onSubmit { commit() }
            Slider(
                value: Binding(
                    get: { Double(min(
                        max(Int(text.wrappedValue) ?? limits.lowerBound, limits.lowerBound),
                        limits.upperBound
                    )) },
                    set: { text.wrappedValue = String(Int($0.rounded())) }
                ),
                in: Double(limits.lowerBound) ... Double(max(limits.lowerBound + 1, limits.upperBound)),
                step: 1,
                onEditingChanged: { editing in if !editing { commit() } }
            )
            .disabled(limits.lowerBound == limits.upperBound)
            .accessibilityLabel(title)
        }
    }

    private func commit() {
        if valid, changed, let first = Int(first), let last = Int(last) { save(first, last) }
    }
}
