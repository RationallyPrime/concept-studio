import CoreGraphics
import Foundation

/// One tracked part of a take, frame by frame. It belongs to the exact source movie, not to a render.
/// White is always the part to change.
struct RepairMask: Codable, Equatable {
    /// One finished picture per frame, made in another tool and copied beside the take.
    struct Prepared: Codable, Equatable {
        let firstFrame: Int
        let digests: [String]
        /// The files mark the part to keep in white, so they are inverted when read.
        let whiteKeeps: Bool
    }

    struct Approval: Codable, Equatable {
        let frames: Range<Int>
        /// The share of the picture that may change, for each approved frame.
        let coverage: [Double]
        /// Covers every mask pixel in the range.
        let digest: String
    }

    let sourceDigest: String
    let width: Int
    let height: Int
    var frames: Range<Int> {
        didSet { approval = nil }
    }

    var change = RepairMaskRegion() {
        didSet { approval = nil }
    }

    var protected: [RepairMaskRegion] = [] {
        didSet { approval = nil }
    }

    var prepared: Prepared? {
        didSet { approval = nil }
    }

    private(set) var approval: Approval?

    init(sourceDigest: String, width: Int, height: Int, frames: Range<Int>) {
        self.sourceDigest = sourceDigest
        self.width = width
        self.height = height
        self.frames = frames
    }

    func state(at frame: Int) -> RepairMaskRegion.State {
        if let prepared {
            let ready = prepared.digests.indices.contains(frame - prepared.firstFrame)
            if !ready { return .waiting }
        } else if [.lost, .waiting, .absent].contains(change.state(at: frame)) {
            return change.state(at: frame)
        }
        let states = protected.map { $0.state(at: frame) }
        return states.first { $0 == .lost } ?? states.first { $0 == .waiting }
            ?? (prepared == nil ? change.state(at: frame) : .drawn)
    }

    /// The first reason this range cannot be approved, before any pixel is read.
    func problem(in range: Range<Int>) -> String? {
        guard !range.isEmpty, range.lowerBound >= frames.lowerBound, range.upperBound <= frames.upperBound else {
            return "Choose a range inside the marked frames."
        }
        if prepared == nil, change.drawn.isEmpty { return "Draw around the part to change first." }
        for frame in range {
            if prepared == nil, change.outline(at: frame)?.isEmpty ?? true {
                return "The part to change is missing at frame \(frame). Draw it there or approve a shorter range."
            }
            if let prepared, !prepared.digests.indices.contains(frame - prepared.firstFrame) {
                return "The prepared pictures do not cover frame \(frame)."
            }
            if protected.contains(where: { $0.outline(at: frame) == nil }) {
                return "A protected area is missing at frame \(frame). Draw it there or mark it out of view."
            }
        }
        return nil
    }

    mutating func approve(_ approval: Approval) {
        self.approval = approval
    }

    /// Eight-bit coverage from the top left. Nil where a part is lost or not followed yet.
    func pixels(at frame: Int, prepared picture: CGImage? = nil) -> Data? {
        let outline = change.outline(at: frame)
        guard prepared == nil ? outline != nil : picture != nil else { return nil }
        let protections = protected.map { $0.outline(at: frame) }
        guard !protections.contains(nil) else { return nil }
        var bytes = Data(count: width * height)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            func fill(_ points: [CGPoint], white: CGFloat) {
                guard points.count > 2 else { return }
                context.addLines(between: points)
                context.closePath()
                context.setFillColor(gray: white, alpha: 1)
                context.fillPath()
            }
            if let picture {
                context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
                if prepared?.whiteKeeps == true {
                    for index in buffer.indices {
                        buffer[index] = 255 - buffer[index]
                    }
                }
            }
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            if picture == nil { fill(outline ?? [], white: 1) }
            for points in protections {
                fill(points ?? [], white: 0)
            }
            return true
        }
        return drawn ? bytes : nil
    }

    /// The same coverage as opacity, for showing over the movie.
    func overlay(_ pixels: Data) -> CGImage? {
        guard pixels.count == width * height else { return nil }
        // White is premultiplied, so every channel equals the coverage.
        let opacity = Data(pixels.flatMap { [$0, $0, $0, $0] })
        guard let provider = CGDataProvider(data: opacity as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    func image(_ pixels: Data) -> CGImage? {
        guard pixels.count == width * height, let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }
}

/// One outlined part: what the director drew, and where the tracker carried it.
struct RepairMaskRegion: Codable, Equatable, Identifiable {
    enum State: String {
        case drawn = "Drawn here"
        case followed = "Followed"
        case absent = "Out of view"
        case lost = "Lost here"
        case waiting = "Not followed yet"
    }

    var id = UUID()
    /// The director's outlines in source pixels from the top left. An empty one means out of view from there on.
    private(set) var drawn: [Int: [CGPoint]] = [:]
    private(set) var followed: [Int: [CGPoint]] = [:]
    private(set) var lost: Set<Int> = []

    /// The outline a frame follows: the latest one drawn up to it, or the first one drawn after it.
    func source(of frame: Int) -> Int? {
        drawn.keys.filter { $0 <= frame }.max() ?? drawn.keys.min()
    }

    func state(at frame: Int) -> State {
        if let points = drawn[frame] { return points.isEmpty ? .absent : .drawn }
        guard let source = source(of: frame) else { return .waiting }
        if drawn[source]?.isEmpty == true { return source < frame ? .absent : .waiting }
        if followed[frame] != nil { return .followed }
        return lost.contains(frame) ? .lost : .waiting
    }

    /// Nil where nobody knows where the part is. It never falls back to a larger area.
    func outline(at frame: Int) -> [CGPoint]? {
        state(at: frame) == .absent ? [] : drawn[frame] ?? followed[frame]
    }

    /// Frames that followed the changed outline start over. Work between other outlines stays.
    mutating func draw(_ points: [CGPoint]?, at frame: Int) {
        let before = self
        drawn[frame] = points
        func changed(_ other: Int) -> Bool {
            let source = source(of: other)
            return source != before.source(of: other) || source == frame
        }
        followed = followed.filter { !changed($0.key) && $0.key != frame }
        lost = lost.filter { !changed($0) && $0 != frame }
    }

    struct Span: Equatable {
        let source: Int
        let frames: [Int]
    }

    /// Runs of frames still to follow, each starting beside its outline.
    func spans(in frames: Range<Int>) -> [Span] {
        let waiting = Dictionary(grouping: frames.filter { state(at: $0) == .waiting }) { source(of: $0) }
        return waiting.flatMap { source, frames -> [Span] in
            guard let source, let points = drawn[source], !points.isEmpty else { return [] }
            let later = frames.filter { $0 > source }.max().map { Array(source + 1 ... $0) }
            let earlier = frames.filter { $0 < source }.min().map { Array(($0 ..< source).reversed()) }
            return [later, earlier].compactMap(\.self).map { Span(source: source, frames: $0) }
        }.sorted { ($0.source, $0.frames[0]) < ($1.source, $1.frames[0]) }
    }

    /// Move the drawn outline with the tracked boxes. The frames after the last box are lost.
    mutating func follow(_ span: Span, boxes: [CGRect]) {
        guard let points = drawn[span.source], !points.isEmpty else { return }
        let from = Self.bounds(points)
        for (index, frame) in span.frames.enumerated() {
            guard boxes.indices.contains(index), from.width > 0, from.height > 0 else {
                // A longer run starts again at the outline, so it can lose a frame that an earlier run found.
                lost.insert(frame)
                followed[frame] = nil
                continue
            }
            let box = boxes[index]
            lost.remove(frame)
            followed[frame] = points.map {
                CGPoint(
                    x: box.minX + ($0.x - from.minX) * box.width / from.width,
                    y: box.minY + ($0.y - from.minY) * box.height / from.height
                )
            }
        }
    }

    static func bounds(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .null }
        return points.reduce(CGRect(origin: first, size: .zero)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
    }
}
