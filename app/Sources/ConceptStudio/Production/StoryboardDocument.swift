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

    /// What one place in the grid holds. Words too long for a page go on in the next place, without the picture.
    private struct Board {
        let panel: Int
        let words: NSAttributedString
        let isContinued: Bool
    }

    private var boards: [Board] {
        panels.indices.flatMap { index -> [Board] in
            var boards: [Board] = [], rest = words(for: index)
            repeat {
                let isContinued = !boards.isEmpty
                if isContinued {
                    let heading = NSMutableAttributedString(attributedString: heading(index, "continued"))
                    heading.append(rest)
                    rest = heading
                }
                let room = aspect < 1 || isContinued ? body.height : body.height - picture.height - 6
                let end = lengthFitting(rest, width: isContinued ? column : textWidth, height: room)
                boards.append(Board(
                    panel: index, words: rest.attributedSubstring(from: NSRange(location: 0, length: end)),
                    isContinued: isContinued
                ))
                rest = rest.attributedSubstring(from: NSRange(location: end, length: rest.length - end))
            } while rest.length > 0
            return boards
        }
    }

    /// Rows for each page, as positions in `boards`. A row is as tall as its longest text.
    private func pages(of boards: [Board]) -> [[Range<Int>]] {
        var pages: [[Range<Int>]] = [], used = 0.0
        for first in stride(from: 0, to: boards.count, by: Self.columns) {
            let row = first ..< min(first + Self.columns, boards.count)
            let height = rowHeight(boards[row])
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
        let boards = boards, pages = pages(of: boards)
        for (index, rows) in pages.enumerated() {
            context.beginPDFPage(nil)
            context.translateBy(x: 0, y: paper.height)
            context.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            drawHeader(page: index + 1, of: pages.count)
            var top = body.minY
            for row in rows {
                for (place, board) in boards[row].enumerated() {
                    draw(board, at: CGPoint(x: body.minX + Double(place) * (column + Self.gutter), y: top))
                }
                top += rowHeight(boards[row]) + Self.gutter
            }
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func rowHeight(_ row: ArraySlice<Board>) -> Double {
        let tallest = row.map { board in
            if board.isContinued { return height(of: board.words, width: column) }
            let text = height(of: board.words, width: textWidth)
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

    private func draw(_ board: Board, at origin: CGPoint) {
        if board.isContinued {
            let place = CGRect(x: origin.x, y: origin.y, width: column, height: body.maxY - origin.y)
            board.words.draw(with: place, options: .usesLineFragmentOrigin)
            return
        }
        let frame = CGRect(origin: origin, size: picture)
        NSColor(white: 0.93, alpha: 1).setFill()
        frame.fill()
        if let image = panels[board.panel].picture {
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
        board.words.draw(
            with: CGRect(x: left, y: top, width: textWidth, height: body.maxY - top),
            options: .usesLineFragmentOrigin
        )
    }

    private func heading(_ index: Int, _ note: String? = nil) -> NSAttributedString {
        let name = ["\(index + 1) · \(panels[index].name)", note].compactMap(\.self).joined(separator: ", ")
        return Self.text(name + (note == nil ? "" : "\n"), .systemFont(ofSize: 10, weight: .bold))
    }

    private func words(for index: Int) -> NSAttributedString {
        let panel = panels[index]
        let small = NSFont.systemFont(ofSize: 8.5)
        let all = NSMutableAttributedString(attributedString: heading(index))
        func add(_ string: String, _ font: NSFont, color: NSColor = .black) {
            let string = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if !string.isEmpty { all.append(Self.text("\n" + string, font, color: color)) }
        }
        let timing = Self.timecode(panel.start) + " · " + Self.seconds(panel.length)
        add([timing, panel.stand].compactMap(\.self).joined(separator: " · "), small, color: .darkGray)
        add(panel.action, small)
        for line in panel.lines {
            add("\(line.speaker): “\(line.text)”", NSFontManager.shared.convert(small, toHaveTrait: .italicFontMask))
        }
        for (label, note) in [("Sound", panel.sound), ("Music", panel.music)] where !note.isEmpty {
            add("\(label): \(note)", small, color: .darkGray)
        }
        return all
    }

    /// How much of the text fits, up to the end of a word. A single word that does not fit is taken whole.
    private func lengthFitting(_ text: NSAttributedString, width: Double, height room: Double) -> Int {
        guard height(of: text, width: width) > room else { return text.length }
        let string = text.string as NSString
        var ends: [Int] = []
        string.enumerateSubstrings(
            in: NSRange(location: 0, length: string.length), options: [.byWords, .substringNotRequired]
        ) { _, _, enclosing, _ in ends.append(enclosing.upperBound) }
        // The most words that fit.
        var low = 0, high = ends.count
        while low < high {
            let middle = (low + high + 1) / 2
            let part = text.attributedSubstring(from: NSRange(location: 0, length: ends[middle - 1]))
            if height(of: part, width: width) <= room { low = middle } else { high = middle - 1 }
        }
        return low > 0 ? ends[low - 1] : text.length
    }

    private func height(of text: NSAttributedString, width: Double) -> Double {
        text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin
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
