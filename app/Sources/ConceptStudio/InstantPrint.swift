import AppKit
import CoreText
import SwiftUI

enum InstantPrint {
    static let frame = Color(red: 0.157, green: 0.157, blue: 0.157)
    static let frameText = Color(red: 0.949, green: 0.949, blue: 0.949)
    static let frameItem = Color(red: 0.902, green: 0.906, blue: 0.910)
    static let frameMuted = Color(red: 0.643, green: 0.655, blue: 0.659)
    static let frameRule = Color.white.opacity(0.16)
    static let selectedStep = Color(red: 0.349, green: 0.220, blue: 0.157)
    static let developer = Color(red: 0.973, green: 0.388, blue: 0.098)
    static let developerButton = Color(red: 0.769, green: 0.255, blue: 0.0)
    /// The work surface stays light in dark mode (PRODUCTION-DESIGN: every screen but Take review and the Scene
    /// viewer is light). Use `instantPrintGround()` for a full surface so text and controls on it stay light too.
    static let ground = Color(red: 0.961, green: 0.961, blue: 0.957)
    static let paper = Color(red: 0.988, green: 0.988, blue: 0.984)
    static let ink = Color(red: 0.149, green: 0.165, blue: 0.196)
    static let inkSecondary = Color(red: 0.333, green: 0.337, blue: 0.369)
    static let rule = Color(red: 0.820, green: 0.824, blue: 0.851)
    static let chip = Color(red: 0.922, green: 0.922, blue: 0.922)
    static let chipText = Color(red: 0.286, green: 0.298, blue: 0.333)
    static let attention = Color(red: 0.965, green: 0.816, blue: 0.820)
    static let idleDot = Color(red: 0.910, green: 0.525, blue: 0.545)
    static let attentionWash = Color(red: 0.992, green: 0.949, blue: 0.949)
    static let attentionText = Color(red: 0.600, green: 0.098, blue: 0.118)
    static let triggerMark = Color(red: 0.973, green: 0.839, blue: 0.765)
    static let demo = Color(red: 0.227, green: 0.333, blue: 0.275)
    static let demoText = Color(red: 0.937, green: 0.949, blue: 0.937)
    static let filterTrack = Color(red: 0.933, green: 0.933, blue: 0.933)
    static let filterSelected = Color(red: 0.251, green: 0.255, blue: 0.251)

    static let displayFontName = "UbuntuSans-Bold"

    /// The trigger's display face, bundled with the app (Ubuntu Font Licence 1.0).
    static func display(size: CGFloat) -> Font {
        registerFonts
        return .custom(displayFontName, size: size)
    }

    private static let registerFonts: Void = {
        guard let url = Bundle.module.url(forResource: "UbuntuSans-Bold", withExtension: "ttf", subdirectory: "Fonts")
        else { return }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
    }()
}

extension View {
    /// The light work surface, with the light colour scheme pinned for everything drawn on it. A view inside
    /// that sets its own scheme (Take review, the sidebar) keeps it.
    func instantPrintGround() -> some View {
        background(InstantPrint.ground).environment(\.colorScheme, .light)
    }
}

enum PrintState: Equatable {
    case final, edited, attention(String?), excluded, other(String)

    var label: String {
        switch self {
        case .final: "Final"
        case .edited: "Edited"
        case .attention: "Needs attention"
        case .excluded: "Excluded"
        case let .other(label): label
        }
    }

    var needsAttention: Bool {
        if case .attention = self { return true }
        return false
    }
}

struct PrintStateChip: View {
    let state: PrintState

    var body: some View {
        Text(state.label)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(state.needsAttention ? InstantPrint.attentionText : InstantPrint.chipText)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(
                state.needsAttention ? InstantPrint.attention : InstantPrint.chip,
                in: RoundedRectangle(cornerRadius: 5)
            )
            .accessibilityLabel("State: \(state.label)")
    }
}

struct TriggerCaption: View {
    let text: String
    let triggers: [String]
    var size: CGFloat = 12.5
    var lineLimit: Int? = 2

    var body: some View {
        Text(marked).font(.system(size: size)).foregroundStyle(InstantPrint.ink)
            .lineLimit(lineLimit).lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var marked: AttributedString {
        var string = AttributedString(text)
        for trigger in triggers where !trigger.isEmpty {
            var searchStart = string.startIndex
            while let range = string[searchStart...].range(of: trigger) {
                string[range].backgroundColor = InstantPrint.triggerMark
                string[range].font = .system(size: size, weight: .semibold)
                searchStart = range.upperBound
            }
        }
        return string
    }
}

struct PrintCard: View {
    let image: ProjectImage
    let state: PrintState
    let triggers: [String]
    let photoHeight: CGFloat
    var selected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TrainingTargetPreview(url: image.url, fill: true)
                .frame(maxWidth: .infinity).frame(height: photoHeight).clipped()
                .opacity(state == .excluded ? 0.55 : 1)
                .overlay { if state == .excluded { StrikeLine() } }
            VStack(alignment: .leading, spacing: 6) {
                TriggerCaption(
                    text: image.caption.isEmpty ? "No caption yet" : image.caption,
                    triggers: image.caption.isEmpty ? [] : triggers
                )
                .frame(height: 32, alignment: .topLeading)
                PrintStateChip(state: state)
                if case let .attention(note?) = state {
                    Text(note).font(.system(size: 11.5)).foregroundStyle(InstantPrint.ink)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(InstantPrint.attention, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 8)
        }
        .padding([.horizontal, .top], 6)
        .background(state.needsAttention ? InstantPrint.attentionWash : InstantPrint.paper)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
        .environment(\.colorScheme, .light)
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 5).strokeBorder(InstantPrint.developer, lineWidth: 2).padding(-3)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(image.id), \(state.label)")
    }
}

struct StrikeLine: View {
    var body: some View {
        GeometryReader { geometry in
            Path { path in
                path.move(to: CGPoint(x: 0, y: geometry.size.height))
                path.addLine(to: CGPoint(x: geometry.size.width, y: 0))
            }
            .stroke(.white.opacity(0.9), lineWidth: 1.5)
        }
        .allowsHitTesting(false)
    }
}

struct PrintButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, plain }
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14.5, weight: kind == .primary ? .bold : kind == .plain ? .regular : .semibold))
            .foregroundStyle(kind == .primary ? Color.white : InstantPrint.ink)
            .lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 34)
            .background(background, in: RoundedRectangle(cornerRadius: 6))
            .overlay {
                if kind == .plain {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(InstantPrint.rule, lineWidth: 1)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: 6))
    }

    private var background: Color {
        switch kind {
        case .primary: InstantPrint.developerButton
        case .secondary: InstantPrint.chip
        case .plain: Color.white
        }
    }
}

struct PrintPanel<Content: View>: View {
    var padding: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 6))
            .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
            .environment(\.colorScheme, .light)
    }
}

struct PrintFigure: View {
    let value: String
    let label: String
    var size: CGFloat = 40

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(InstantPrint.display(size: size)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.system(size: 13.5)).foregroundStyle(StudioStyle.supportingText)
        }
        .accessibilityElement(children: .combine)
    }
}

struct StudioDefinitionsList: View {
    let terms: [StudioTerm]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(terms) { term in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(term.title).font(.headline)
                        Text(term.definition).foregroundStyle(StudioStyle.supportingText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(18)
            .frame(width: 420, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 480)
    }
}

/// An ink selection on a neutral track, including when the window is in dark appearance.
struct InkSegmentStyle: ButtonStyle {
    let selected: Bool
    /// On the charcoal film-back the same selection is drawn the other way round.
    var onFrame = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13)).lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundStyle(selected == onFrame ? InstantPrint.ink : InstantPrint.frameText)
            .background(fill, in: RoundedRectangle(cornerRadius: 6))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var fill: Color {
        guard selected else { return .clear }
        return onFrame ? InstantPrint.frameItem : InstantPrint.filterSelected
    }
}
