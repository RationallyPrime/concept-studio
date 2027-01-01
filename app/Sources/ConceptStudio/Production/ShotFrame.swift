import ConceptCore
import Foundation
import PrevisCore

enum ShotAspect: CaseIterable, RawRepresentable, Codable {
    case cinema, landscape, standard, square, portrait, tall

    static let choices: [Self] = [.cinema, .landscape, .standard, .square, .portrait]

    fileprivate var shape: ShotCanvas {
        switch self {
        case .cinema: .init(width: 21, height: 9)
        case .landscape: .init(width: 16, height: 9)
        case .standard: .init(width: 4, height: 3)
        case .square: .init(width: 1, height: 1)
        case .portrait: .init(width: 9, height: 16)
        case .tall: .init(width: 3, height: 4)
        }
    }

    init?(rawValue: String) {
        guard let aspect = Self.allCases.first(where: { $0.rawValue == rawValue }) else { return nil }
        self = aspect
    }

    var rawValue: String {
        "\(shape.width):\(shape.height)"
    }

    var ratio: Double {
        shape.aspect
    }

    /// The canvas a new shot of this shape starts with, about half a megapixel. It is what choosing the shape in Setup
    /// gives, except that a 9:16 shot starts at the size it always has.
    var startingCanvas: ShotCanvas {
        self == .portrait ? .portrait9x16 : ShotFrame.documentCanvas(for: self, megapixels: 0.5)
    }

    /// The size of an H3 Image picture in this shape, about one megapixel.
    var stillCanvas: ShotCanvas {
        ShotFrame.documentCanvas(for: self, megapixels: 1)
    }

    /// The shape to name in Setup for a new shot whose canvas rounds to a slightly different ratio.
    static func named(startingWith canvas: ShotCanvas) -> Self? {
        choices.first { $0 != .portrait && $0.startingCanvas == canvas }
    }

    /// The pod names its 1536 × 640 nominal canvas "21:9".
    fileprivate var podShape: ShotCanvas {
        self == .cinema ? .init(width: 1536, height: 640) : shape
    }
}

struct ShotFrame {
    private let canvas: ShotCanvas
    private let needsHalfSize: Bool
    let aspect: ShotAspect?
    let megapixels: Double

    init(shot: Shot, plan: ShotPlan) {
        canvas = shot.canvas
        needsHalfSize = shot.model == .ltx25 && plan.source(for: .last) == .none && plan.ltxDraftOnly != true
        let saved = plan.controls[ShotPlan.megapixels.fieldID]?.doubleValue ?? 0.5
        if let choice = plan.namedAspect, Self.validMegapixels.contains(saved),
           Self.documentCanvas(for: choice, megapixels: saved) == shot.canvas {
            aspect = choice
            megapixels = saved
        } else {
            aspect = ShotAspect.allCases.first { abs($0.ratio - shot.canvas.aspect) < 1e-9 }
            megapixels = saved
        }
    }

    /// The dimensions frozen at submission, even after Setup has moved on to another canvas.
    static func resolution(for request: TakeRequest) -> ShotCanvas? {
        if let canvas = request.solar?.canvas { return canvas }
        let controls = request.controls
        if request.renderModel == .ltx25 {
            let scale = request.graph["upscale"] == nil ? 1 : 2
            let axes = 1 ... (6208 / scale)
            guard let width = controls["video.width"]?.intValue, let height = controls["video.height"]?.intValue,
                  axes.contains(width), axes.contains(height) else { return nil }
            return ShotCanvas(width: width * scale, height: height * scale)
        }
        guard let name = controls["18.aspect_ratio"]?.stringValue else { return nil }
        if name == "custom" {
            guard let width = controls["18.aspect_ratio.width"]?.intValue,
                  let height = controls["18.aspect_ratio.height"]?.intValue,
                  (256 ... 4096).contains(width), (256 ... 4096).contains(height) else { return nil }
            return ShotCanvas(width: width, height: height)
        }
        guard let aspect = ShotAspect(rawValue: name),
              let mp = controls[ShotPlan.megapixels.fieldID]?.doubleValue,
              validMegapixels.contains(mp) else { return nil }
        return gridCanvas(aspect.podShape, megapixels: mp)
    }

    /// Puts back the frame a take was sent, for takes that kept only their request. Returns whether it now gives
    /// exactly those dimensions.
    static func restore(from request: TakeRequest, to shot: inout Shot, plan: inout ShotPlan) -> Bool {
        guard let sent = resolution(for: request), sent.isValid else { return false }
        let name = request.renderModel == .ltx25 ? nil : request.controls["18.aspect_ratio"]?.stringValue
        let saved = request.controls[ShotPlan.megapixels.fieldID]?.doubleValue
        if let aspect = name.flatMap(ShotAspect.init(rawValue:)), let saved {
            shot.canvas = documentCanvas(for: aspect, megapixels: saved)
            plan.namedAspect = ShotAspect.choices.contains(aspect) ? aspect : nil
            plan.controls[ShotPlan.megapixels.fieldID] = .double(saved)
        } else {
            shot.canvas = sent
            plan.namedAspect = nil
            plan.ltxDraftOnly = request.ltxSingleStageDraft == true ? true : nil
            let pixels = Double(sent.width * sent.height) / 1_000_000
            plan.controls[ShotPlan.megapixels.fieldID] = .double(min(pixels, validMegapixels.upperBound))
        }
        return (try? ShotFrame(shot: shot, plan: plan).resolution()) == sent
    }

    var choice: ShotFrameChoice {
        ShotFrameChoice(canvas: canvas, aspect: aspect, megapixels: megapixels)
    }

    /// One quarter of the requested area, using Setup's own rounding and the same saved aspect.
    var smallerScreenTest: (choice: ShotFrameChoice, pixels: ShotCanvas)? {
        let mp = megapixels / 4
        let named = aspect.flatMap { ShotAspect.choices.contains($0) ? $0 : nil }
        guard let minimum = ShotPlan.catalog?.fields.first(where: { $0.address == ShotPlan.megapixels })?.minimum,
              mp >= minimum, let size = try? resolution(at: mp),
              let document = try? editedCanvas(aspect: named, megapixels: mp), document.isValid else { return nil }
        return (ShotFrameChoice(canvas: document, aspect: named, megapixels: mp), size)
    }

    var title: String {
        if let aspect { return aspect.rawValue }
        let shape = reducedShape
        return "\(shape.width):\(shape.height)"
    }

    private var reducedShape: ShotCanvas {
        var a = canvas.width, b = canvas.height
        while b > 0 {
            (a, b) = (b, a % b)
        }
        let divisor = max(1, a)
        return .init(width: canvas.width / divisor, height: canvas.height / divisor)
    }

    private static let validMegapixels = 0.0625 ... 16.0

    func resolution() throws -> ShotCanvas {
        let size = try resolution(at: megapixels)
        guard needsHalfSize else { return size }
        func aligned(_ axis: Int) -> Int {
            (axis + 32) / 64 * 64
        }
        return ShotCanvas(width: aligned(size.width), height: aligned(size.height))
    }

    private func resolution(at megapixels: Double) throws -> ShotCanvas {
        guard canvas.isValid else { throw StudioError.message("Choose a valid shot canvas.") }
        guard Self.validMegapixels.contains(megapixels) else { throw StudioError.message("Choose a valid resolution.") }
        if let aspect { return Self.gridCanvas(aspect.podShape, megapixels: megapixels) }
        // Saved custom canvases round each continuous axis independently.
        let height = sqrt(megapixels * 1_000_000 / canvas.aspect)
        let size = ShotCanvas(width: Self.roundGrid(height * canvas.aspect), height: Self.roundGrid(height))
        guard [size.width, size.height].allSatisfy({ (256 ... 4096).contains($0) }) else {
            throw StudioError.message("This canvas and resolution exceed the H3 custom size range.")
        }
        return size
    }

    fileprivate func editedCanvas(aspect choice: ShotAspect?, megapixels: Double) throws -> ShotCanvas {
        guard Self.validMegapixels.contains(megapixels) else { throw StudioError.message("Choose a valid resolution.") }
        if let choice { return Self.documentCanvas(for: choice, megapixels: megapixels) }
        _ = try resolution(at: megapixels)
        // Without a Setup aspect the document itself must keep the exact ratio, even at a new MP.
        let shape = reducedShape
        let unit = ShotCanvas(width: 32 * shape.width, height: 32 * shape.height)
        let nearest = Int(sqrt(megapixels * 1_000_000 / Double(unit.width * unit.height)).rounded())
        let minimum = (64 + min(unit.width, unit.height) - 1) / min(unit.width, unit.height)
        let multiple = min(2048 / max(unit.width, unit.height), max(minimum, nearest))
        return .init(width: unit.width * multiple, height: unit.height * multiple)
    }

    fileprivate static func documentCanvas(for aspect: ShotAspect, megapixels: Double) -> ShotCanvas {
        gridCanvas(aspect.podShape, megapixels: megapixels, maximumSide: 2048)
    }

    private static func roundGrid(_ pixels: Double) -> Int {
        max(1, Int((pixels / 32).rounded())) * 32
    }

    /// Mirrors canvas.py grid_canvas, including rounding the long side before deriving the short side.
    private static func gridCanvas(_ shape: ShotCanvas, megapixels: Double, maximumSide: Int = .max) -> ShotCanvas {
        let long = Double(max(shape.width, shape.height)), short = Double(min(shape.width, shape.height))
        let longSide = min(maximumSide, roundGrid(sqrt(megapixels * 1_000_000 * long / short)))
        let shortSide = roundGrid(Double(longSide) * short / long)
        return shape.width >= shape.height ? .init(width: longSide, height: shortSide)
            : .init(width: shortSide, height: longSide)
    }
}

struct ShotFrameChoice: Codable, Equatable {
    var canvas: ShotCanvas
    var aspect: ShotAspect?
    var megapixels: Double
}

extension ShotPlan {
    private static let frameHistoryLimit = 40

    /// Undo and redo restore only the Shots document. When they put back a canvas Setup wrote or replaced, take
    /// the aspect and megapixels that went with it, so Setup and Render match the restored canvas. Returns whether
    /// the plan changed.
    mutating func followHistory(to shot: Shot) -> Bool {
        guard let written = frameHistory?.last(where: { $0.canvas == shot.canvas }) else { return false }
        var updated = self
        updated.applyFrame(written)
        guard updated != self else { return false }
        self = updated
        return true
    }

    mutating func applyFrame(_ choice: ShotFrameChoice) {
        namedAspect = choice.aspect.flatMap { ShotAspect.choices.contains($0) ? $0 : nil }
        controls[Self.megapixels.fieldID] = .double(choice.megapixels)
    }

    private mutating func remember(_ choice: ShotFrameChoice) {
        var history = (frameHistory ?? []).filter { $0.canvas != choice.canvas }
        history.append(choice)
        frameHistory = Array(history.suffix(Self.frameHistoryLimit))
    }

    @MainActor
    mutating func setFrame(
        for shot: Shot, aspect: ShotAspect? = nil, megapixels: Double? = nil, in store: ShotsStore,
        persist: (ShotPlan) throws -> Void = { _ in }
    ) throws {
        let frame = ShotFrame(shot: shot, plan: self)
        let mp = megapixels ?? frame.megapixels
        let choice = (aspect ?? frame.aspect).flatMap { ShotAspect.choices.contains($0) ? $0 : nil }
        let canvas = try frame.editedCanvas(aspect: choice, megapixels: mp)
        try write(
            ShotFrameChoice(canvas: canvas, aspect: choice, megapixels: mp),
            replacing: frame.choice, shot: shot, in: store, persist: persist
        )
    }

    /// An exact size, for a worker that only renders certain ones.
    @MainActor
    mutating func setFrame(for shot: Shot, exactly canvas: ShotCanvas, in store: ShotsStore) throws {
        let megapixels = Double(canvas.width * canvas.height) / 1_000_000
        try write(
            ShotFrameChoice(canvas: canvas, aspect: nil, megapixels: megapixels),
            replacing: ShotFrame(shot: shot, plan: self).choice, shot: shot, in: store
        )
    }

    @MainActor
    private mutating func write(
        _ edited: ShotFrameChoice, replacing previous: ShotFrameChoice, shot: Shot, in store: ShotsStore,
        persist: (ShotPlan) throws -> Void = { _ in }
    ) throws {
        var updated = self
        updated.applyFrame(edited)
        updated.remember(previous)
        updated.remember(edited)
        var persisted = false
        try store.perform(.setCanvas(shot.id, edited.canvas)) {
            try persist(updated)
            persisted = true
        }
        // An equal canvas skips the store's commit, but the plan can still have a new MP or aspect.
        if !persisted { try persist(updated) }
        self = updated
    }

    func applyCanvas(_ shot: Shot, to effective: inout H3CockpitGraph.Overrides) throws {
        guard shot.canvas.isValid else {
            throw StudioError.message("Choose a valid shot canvas.")
        }
        let frame = ShotFrame(shot: shot, plan: self)
        if let aspect = frame.aspect {
            effective[.init(node: "18", input: "aspect_ratio")] = .string(aspect.rawValue)
        } else {
            let size = try frame.resolution()
            effective[.init(node: "18", input: "aspect_ratio")] = .string("custom")
            effective[.init(node: "18", input: "aspect_ratio.width")] = .int(size.width)
            effective[.init(node: "18", input: "aspect_ratio.height")] = .int(size.height)
            effective.removeValue(forKey: Self.megapixels)
        }
    }
}
