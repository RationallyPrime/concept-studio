import SwiftUI

enum StudioStyle {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            NSColor(srgbRed: 0.86, green: 0.86, blue: 0.85, alpha: 1)
        } else {
            NSColor(srgbRed: 0.149, green: 0.165, blue: 0.196, alpha: 1)
        }
    })
    static let actionTint = InstantPrint.developerButton
    static let canvas = Color(nsColor: .textBackgroundColor)
    static let surface = Color(nsColor: .controlBackgroundColor)
    static let supportingText = Color.primary.opacity(0.78)
    static let contentSpacing: CGFloat = 28
}

struct StudioSection<Content: View>: View {
    let title: String
    var subtitle: String?
    var paper = false
    @ViewBuilder var content: Content

    var body: some View {
        if paper {
            PrintPanel { sectionBody }
        } else {
            sectionBody
        }
    }

    private var sectionBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle {
                    Text(subtitle).foregroundStyle(StudioStyle.supportingText).fixedSize(
                        horizontal: false,
                        vertical: true
                    )
                }
            }
            content
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// An underlined text button, for the small ways on from a screen.
struct TextLink: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { Text(title).underline().font(.system(size: 13, weight: .semibold)) }
            .buttonStyle(.plain).foregroundStyle(StudioStyle.accent)
    }
}

struct StudioNotice: View {
    let text: String
    var symbol = "info.circle"

    init(_ text: String, symbol: String = "info.circle") {
        self.text = text
        self.symbol = symbol
    }

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol).foregroundStyle(InstantPrint.inkSecondary)
        }
        .font(.callout)
        .foregroundStyle(InstantPrint.ink)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 6))
        .environment(\.colorScheme, .light)
    }
}

struct DemoBadge: View {
    var body: some View {
        Text("Demo, no charges")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(InstantPrint.demoText)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(InstantPrint.demo, in: RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel("Offline demo. No charges.")
    }
}
