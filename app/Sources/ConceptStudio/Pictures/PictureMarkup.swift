import SwiftUI

struct PictureMarkup: View {
    let source: PictureSource
    @Binding var markup: Data?
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var lines = [[CGPoint]]()
    @State private var current = [CGPoint]()
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading) {
            Text("Mark the base picture").font(.headline)
            Text("Draw over the area to change. Describe the edit in Direction. The red layer is sent separately.")
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .overlay {
                        GeometryReader { geometry in
                            Canvas { context, size in
                                for line in lines + [current] {
                                    var path = Path()
                                    path.addLines(line.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) })
                                    context.stroke(path, with: .color(.red), lineWidth: size.width / 115)
                                }
                            }.contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                    current.append(CGPoint(
                                        x: value.location.x / geometry.size.width,
                                        y: value.location.y / geometry.size.height
                                    ))
                                }.onEnded { _ in
                                    if current.count > 1 { lines.append(current) }
                                    current = []
                                })
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack {
                    Button("Undo") { lines.removeLast() }.disabled(lines.isEmpty)
                    Spacer()
                    Button("Use markup") {
                        do { markup = try Self.render(lines, image: image); dismiss() } catch {
                            self.error = StudioSession.describe(error)
                        }
                    }.disabled(lines.isEmpty)
                }
            } else if error.isEmpty { ProgressView() }
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
        }.padding().frame(width: 640, height: 610)
            .instantPrintGround()
            .task {
                do { let png = try await Task.detached { [source] in try source.input().png }.value
                    image = try MediaEditor.orientedImage(png)
                } catch { self.error = StudioSession.describe(error) }
            }
    }

    static func render(_ lines: [[CGPoint]], image: CGImage) throws -> Data {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        else { throw StudioError.message("Cannot create markup.") }
        context.setStrokeColor(NSColor.red.cgColor)
        context.setLineWidth(CGFloat(image.width) / 115)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for line in lines {
            context.addLines(between: line.map { CGPoint(
                x: $0.x * CGFloat(image.width),
                y: (1 - $0.y) * CGFloat(image.height)
            ) })
            context.strokePath()
        }
        guard let result = context.makeImage() else { throw StudioError.message("Cannot render markup.") }
        return try MediaEditor.png(result)
    }
}
