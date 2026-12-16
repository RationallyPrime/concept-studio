import SwiftUI

enum BetaDocument: String, Identifiable {
    case terms = "TERMS.md"
    case privacy = "PRIVACY.md"
    case license = "LICENSE"
    case thirdPartyLicenses = "THIRD-PARTY-LICENSES.md"

    var id: Self {
        self
    }

    var url: URL {
        guard let url = Bundle.module.url(forResource: rawValue, withExtension: nil) else {
            preconditionFailure("Missing bundled document: \(rawValue)")
        }
        return url
    }

    static let termsVersion = terms.version
    static let privacyVersion = privacy.version

    private var version: Int {
        guard let source = try? String(contentsOf: url, encoding: .utf8),
              let match = source.firstMatch(of: /(?m)^\*Version ([0-9]+),/),
              let version = Int(match.1), version > 0 else {
            preconditionFailure("\(rawValue) needs a positive version in its header.")
        }
        return version
    }
}

/// Both entry points open a reader inside the current window, including before acceptance.
struct BetaDocumentLinks: View {
    @State private var selected: BetaDocument?

    var body: some View {
        HStack(spacing: 16) {
            Button("Terms of use") { selected = .terms }
            Button("Privacy") { selected = .privacy }
        }
        .buttonStyle(.link)
        .sheet(item: $selected) { BetaDocumentReader(first: $0) }
    }
}

struct BetaDocumentButton: View {
    let title: String
    let document: BetaDocument
    @State private var presenting = false

    var body: some View {
        Button(title) { presenting = true }
            .buttonStyle(.link)
            .sheet(isPresented: $presenting) { BetaDocumentReader(first: document) }
    }
}

private struct BetaDocumentReader: View {
    let first: BetaDocument
    @State private var path: [BetaDocument] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 12) {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        block
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(24)
            }
            .id(document)
            .environment(\.openURL, OpenURLAction { url in
                guard url.isFileURL, let target = BetaDocument(rawValue: url.lastPathComponent) else {
                    return .systemAction
                }
                path.append(target)
                return .handled
            })
            Divider()
            HStack {
                if !path.isEmpty { Button("Back") { path.removeLast() } }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(minWidth: 340, idealWidth: 560, minHeight: 240, idealHeight: 490)
        .instantPrintGround()
    }

    private var document: BetaDocument {
        path.last ?? first
    }

    private var blocks: [DocumentBlock] {
        // The licence linked from the terms is plain text. The two policies use Markdown.
        let url = document.url
        do {
            if document == .license {
                return try [.paragraph(AttributedString(String(contentsOf: url, encoding: .utf8)), listDepth: 0)]
            }
            let markdown = try AttributedString(contentsOf: url, baseURL: url.deletingLastPathComponent())
            return DocumentBlock.read(markdown)
        } catch {
            preconditionFailure("Unreadable bundled document: \(url.lastPathComponent)")
        }
    }
}

private enum DocumentBlock: View {
    case heading(AttributedString, level: Int)
    case paragraph(AttributedString, listDepth: Int)
    case tableRow([AttributedString], header: Bool)

    static func read(_ markdown: AttributedString) -> [Self] {
        var blocks: [Self] = []
        for (intent, range) in markdown.runs[\.presentationIntent] {
            let text = AttributedString(markdown[range])
            let components = intent?.components ?? []
            switch components.first?.kind {
            case let .header(level):
                blocks.append(.heading(text, level: level))
            case let .tableCell(column):
                if column > 0, case let .tableRow(cells, header) = blocks.last {
                    blocks[blocks.count - 1] = .tableRow(cells + [text], header: header)
                } else {
                    blocks.append(.tableRow([text], header: components.contains { $0.kind == .tableHeaderRow }))
                }
            default:
                let depth = components.count(where: { $0.kind == .unorderedList })
                blocks.append(.paragraph(text, listDepth: depth))
            }
        }
        return blocks
    }

    var body: some View {
        switch self {
        case let .heading(text, level):
            Text(text).font(level == 1 ? .title2.bold() : .headline)
                .padding(.top, level == 1 ? 0 : 8).accessibilityAddTraits(.isHeader)
        case let .paragraph(text, depth):
            HStack(alignment: .firstTextBaseline) {
                if depth > 0 { Text("•").accessibilityHidden(true) }
                Text(text)
            }.padding(.leading, CGFloat(max(0, depth - 1)) * 16)
        case let .tableRow(cells, header):
            GridRow(alignment: .firstTextBaseline) {
                ForEach(Array(cells.enumerated()), id: \.offset) { column, text in
                    Text(text).fontWeight(header || column == 0 ? .semibold : .regular)
                }
            }.accessibilityElement(children: .combine)
        }
    }
}
