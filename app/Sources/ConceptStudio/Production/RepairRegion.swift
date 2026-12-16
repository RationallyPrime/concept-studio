import ConceptCore
import CoreGraphics
import Foundation

/// Integer source pixels, measured from the top left. The selection excludes the viewer's letterbox.
struct RepairRegion: Codable, Equatable {
    let sourceWidth: Int
    let sourceHeight: Int
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    var featherPixels: Int?

    /// Keep at least one solid pixel. A full-frame mask has no inner edges to soften.
    var maximumFeather: Int {
        if width == sourceWidth, height == sourceHeight { return 0 }
        return (max(1, min(width, height)) - 1) / 2
    }

    var feather: Int {
        featherPixels ?? min(16, min(width, height) / 6)
    }

    func fits(width: Int, height: Int) -> Bool {
        sourceWidth == width && sourceHeight == height && x >= 0 && y >= 0 && self.width > 0 && self.height > 0
            && (featherPixels.map { (0 ... maximumFeather).contains($0) } ?? true)
            && self.width <= width && self.height <= height && x <= width - self.width && y <= height - self.height
    }

    static func picture(in view: CGSize, width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0, view.width > 0, view.height > 0 else { return .zero }
        let scale = min(view.width / CGFloat(width), view.height / CGFloat(height))
        let size = CGSize(width: CGFloat(width) * scale, height: CGFloat(height) * scale)
        return CGRect(
            x: (view.width - size.width) / 2,
            y: (view.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    static func selection(from a: CGPoint, to b: CGPoint, in view: CGSize, width: Int, height: Int) -> Self? {
        let picture = picture(in: view, width: width, height: height)
        let rect = CGRect(
            x: min(a.x, b.x),
            y: min(a.y, b.y),
            width: abs(b.x - a.x),
            height: abs(b.y - a.y)
        ).intersection(picture)
        guard !rect.isEmpty, !rect.isNull else { return nil }
        let scale = CGFloat(width) / picture.width
        let x = max(0, Int(floor((rect.minX - picture.minX) * scale)))
        let y = max(0, Int(floor((rect.minY - picture.minY) * scale)))
        let endX = min(width, Int(ceil((rect.maxX - picture.minX) * scale)))
        let endY = min(height, Int(ceil((rect.maxY - picture.minY) * scale)))
        return Self(sourceWidth: width, sourceHeight: height, x: x, y: y, width: endX - x, height: endY - y)
    }

    func rect(in view: CGSize) -> CGRect {
        let picture = Self.picture(in: view, width: sourceWidth, height: sourceHeight)
        let scale = picture.width / CGFloat(sourceWidth)
        return CGRect(
            x: picture.minX + CGFloat(x) * scale,
            y: picture.minY + CGFloat(y) * scale,
            width: CGFloat(width) * scale,
            height: CGFloat(height) * scale
        )
    }

    func retainMask(in project: ProductionProject) throws -> TakeInput {
        guard fits(width: sourceWidth, height: sourceHeight),
              !sourceWidth.multipliedReportingOverflow(by: sourceHeight).overflow else {
            throw StudioError.message("The mask does not fit its source movie.")
        }
        // Fade inward once on the Mac. A blur on the worker would spill beyond the marks.
        let levels = (0 ... feather).map { distance -> UInt8 in
            let t = Double(distance + 1) / Double(feather + 1)
            return UInt8((255 * t * t * (3 - 2 * t)).rounded())
        }
        func weights(start: Int, count: Int, limit: Int) -> [UInt8] {
            (0 ..< count).map { i in
                let near = start == 0 ? feather : i
                let far = start + count == limit ? feather : count - 1 - i
                return levels[min(near, far, feather)]
            }
        }
        let columns = weights(start: x, count: width, limit: sourceWidth)
        let rows = weights(start: y, count: height, limit: sourceHeight)
        var bytes = Data(count: sourceWidth * sourceHeight)
        bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for row in rows.indices {
                let start = (y + row) * sourceWidth + x
                for col in columns.indices {
                    buffer[start + col] = min(rows[row], columns[col])
                }
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("region.png")
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(
                  width: sourceWidth, height: sourceHeight, bitsPerComponent: 8, bitsPerPixel: 8,
                  bytesPerRow: sourceWidth, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: 0),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw StudioError.message("Could not create the selected repair mask.") }
        try MediaEditor.png(image).write(to: file)
        return try project.retainTakeInput(
            file, role: "mask", slot: "Source pixel region", sourceID: nil, socket: .init(node: "11", input: "image")
        )
    }
}
