import AppKit
import PrevisCore

/// A scene's boards on paper, in cut order. Text stays text, so the file can be searched and copied from.
@MainActor struct StoryboardDocument {
    struct Panel {
        let name: String
        /// When it starts in the scene and how long it stays, both in 24 fps frames.
        let start: Int
        let length: Int
        var picture: CGImage?
        /// What the picture is, when it is not from the chosen take.
        var stand: String?
        var action = ""
        var lines: [(speaker: String, text: String)] = []
        var sound = ""
        var music = ""
    }

    static let letter = CGSize(width: 792, height: 612)
    static let a4 = CGSize(width: 842, height: 595)
    static var localPaper: CGSize {
        Locale.current.measurementSystem == .us ? letter : a4
    }

    let title: String
    let production: String
    let panels: [Panel]
    /// Width over height of the scene's picture.
    let aspect: Double
    var paper = localPaper

    private static let margin = 36.0
    private static let gutter = 18.0
    private static let columns = 3
    private static let header = 34.0
    private static let footer = 14.0

    private var column: Double {
        (paper.width - 2 * Self.margin - Double(Self.columns - 1) * Self.gutter) / Double(Self.columns)
    }

    /// A tall picture leaves room for its words beside it. A wide one takes the column and has them underneath.
    private var picture: CGSize {
        aspect < 1 ? CGSize(width: column * 0.45, height: column * 0.45 / aspect)
            : CGSize(width: column, height: column / aspect)
    }

    private var textWidth: Double {
        aspect < 1 ? column - picture.width - 8 : column
    }

    private var body: CGRect {
        CGRect(
            x: Self.margin, y: Self.margin + Self.header, width: paper.width - 2 * Self.margin,
            height: paper.height - 2 * Self.margin - Self.header - Self.footer
        )
    }

    /// Rows of panels for each page. A row is as tall as its longest text, so what the director wrote is printed.
    var pages: [[Range<Int>]] {
        var pages: [[Range<Int>]] = [], used = 0.0
        for first in stride(from: 0, to: panels.count, by: Self.columns) {
            let row = first ..< min(first + Self.columns, panels.count)
            let height = rowHeight(row)
            if pages.isEmpty || used + Self.gutter + height > body.height {
                pages.append([row])
                used = height
            } else {
                pages[pages.count - 1].append(row)
                used += Self.gutter + height
            }
        }
        return pages
    }

    func pdf() throws -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: paper)
        let info = [kCGPDFContextTitle: title + " · Storyboard"] as CFDictionary
        guard !panels.isEmpty, let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: &box, info) else {
            throw StudioError.message("The storyboard could not be drawn.")
        }
        let pages = pages
        for (index, rows) in pages.enumerated() {
            context.beginPDFPage(nil)
            context.translateBy(x: 0, y: paper.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            drawHeader(page: index + 1, of: pages.count)
            var top = body.minY
            for row in rows {
                for (place, panel) in row.enumerated() {
                    draw(panel, at: CGPoint(x: body.minX + Double(place) * (column + Self.gutter), y: top))
                }
                top += rowHeight(row) + Self.gutter
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func rowHeight(_ row: Range<Int>) -> Double {
        let tallest = row.map { panel in
            let text = height(of: words(for: panel))
            return aspect < 1 ? max(picture.height, text) : picture.height + 6 + text
        }.max() ?? 0
        return min(tallest, body.height)
    }

    private func drawHeader(page: Int, of count: Int) {
        let length = panels.last.map { $0.start + $0.length } ?? 0
        let top = CGRect(x: Self.margin, y: Self.margin, width: paper.width - 2 * Self.margin, height: 20)
        Self.text(title, .systemFont(ofSize: 15, weight: .bold)).draw(with: top, options: Self.oneLine)
        let summary = "\(panels.count) \(panels.count == 1 ? "board" : "boards") · " + Self.seconds(length)
        Self.text(summary, .systemFont(ofSize: 9), color: .darkGray, alignment: .right)
            .draw(with: top.offsetBy(dx: 0, dy: 5), options: Self.oneLine)
        let bottom = CGRect(
            x: top.minX, y: paper.height - Self.margin - 8, width: top.width, height: 12
        )
        Self.text(production, .systemFont(ofSize: 8), color: .darkGray).draw(with: bottom, options: Self.oneLine)
        Self.text("\(page) of \(count)", .systemFont(ofSize: 8), color: .darkGray, alignment: .right)
            .draw(with: bottom, options: Self.oneLine)
    }

    private func draw(_ index: Int, at origin: CGPoint) {
        let panel = panels[index]
        let frame = CGRect(origin: origin, size: picture)
        NSColor(white: 0.93, alpha: 1).setFill()
        frame.fill()
        if let image = panel.picture {
            // The whole picture, as the scene shows it when a take has another shape.
            let fit = min(frame.width / Double(image.width), frame.height / Double(image.height))
            let size = CGSize(width: Double(image.width) * fit, height: Double(image.height) * fit)
            NSImage(cgImage: image, size: size).draw(
                in: CGRect(
                    x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                    width: size.width, height: size.height
                ),
                from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil
            )
        }
        NSColor(white: 0.2, alpha: 1).setStroke()
        let border = NSBezierPath(rect: frame)
        border.lineWidth = 0.5
        border.stroke()
        let left = aspect < 1 ? frame.maxX + 8 : frame.minX
        let top = aspect < 1 ? frame.minY : frame.maxY + 6
        words(for: index).draw(
            with: CGRect(x: left, y: top, width: textWidth, height: body.maxY - top),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        )
    }

    /// A direction can be a whole written prompt, longer than a page. Then its end is left out, marked with an
    /// ellipsis, and the spoken lines stay.
    private func words(for index: Int) -> NSAttributedString {
        let room = aspect < 1 ? body.height : body.height - picture.height - 6
        var action = panels[index].action, text = words(for: index, action: action)
        while height(of: text) > room, let end = action.dropLast(max(1, action.count / 10)).lastIndex(of: " ") {
            action = String(action[..<end])
            text = words(for: index, action: action + "…")
        }
        return text
    }

    private func words(for index: Int, action: String) -> NSAttributedString {
        let panel = panels[index]
        let small = NSFont.systemFont(ofSize: 8.5)
        let all = NSMutableAttributedString(attributedString: Self.text(
            "\(index + 1) · \(panel.name)", .systemFont(ofSize: 10, weight: .bold)
        ))
        func add(_ string: String, _ font: NSFont, color: NSColor = .black) {
            let string = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !string.isEmpty { all.append(Self.text("\n" + string, font, color: color)) }
        }
        let timing = Self.timecode(panel.start) + " · " + Self.seconds(panel.length)
        add([timing, panel.stand].compactMap(\.self).joined(separator: " · "), small, color: .darkGray)
        add(action, small)
        for line in panel.lines {
            add("\(line.speaker): “\(line.text)”", NSFontManager.shared.convert(small, toHaveTrait: .italicFontMask))
        }
        for (label, note) in [("Sound", panel.sound), ("Music", panel.music)] where !note.isEmpty {
            add("\(label): \(note)", small, color: .darkGray)
        }
        return all
    }

    private func height(of text: NSAttributedString) -> Double {
        text.boundingRect(
            with: CGSize(width: textWidth, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin
        ).height.rounded(.up)
    }

    private static let oneLine: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]

    private static func text(
        _ string: String, _ font: NSFont, color: NSColor = .black, alignment: NSTextAlignment = .left
    ) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.paragraphSpacing = 2
        return NSAttributedString(
            string: string, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]
        )
    }

    private static func timecode(_ frame: Int) -> String {
        EditorialReviewRevision.timecode(frame: frame)
    }

    private static func seconds(_ frames: Int) -> String {
        (Double(frames) / Double(FrameGrid.fps)).formatted(.number.precision(.fractionLength(1))) + " s"
    }
}
