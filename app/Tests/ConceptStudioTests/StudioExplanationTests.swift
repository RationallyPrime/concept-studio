import AppKit
@testable import ConceptStudio
import Foundation
import Testing

@Suite("Owner explanation and glossary")
@MainActor
struct StudioExplanationTests {
    @Test func narrowSizingProbesCannotChangeTheDisplayedParagraphContainer() throws {
        let view = NSTextView(frame: CGRect(x: 0, y: 0, width: 712, height: 400))
        view.textContainerInset = .zero
        let container = try #require(view.textContainer)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        view.textStorage?.setAttributedString(StudioGlossaryParagraph.attributed(StudioIntroduction.ownerParagraphs[0]))
        let displayedWidth = container.containerSize.width
        let narrow = StudioGlossaryParagraph.measuredSize(of: view, proposedWidth: 0)
        let actual = StudioGlossaryParagraph.measuredSize(of: view, proposedWidth: 712)
        _ = StudioGlossaryParagraph.measuredSize(of: view, proposedWidth: 1)
        #expect(container.containerSize.width == displayedWidth)
        #expect(view.bounds.width == 712)
        #expect(narrow.height > actual.height)
        #expect(actual.width == 712 && actual.height > 0 && actual.height < 400)
    }

    @Test func everyIntroducedTermHasAnIndividualHoverDefinitionAndLocalLink() {
        var linked: Set<StudioTerm> = []
        for paragraph in StudioIntroduction.ownerParagraphs + StudioIntroduction.continuation {
            let native = StudioGlossaryParagraph.attributed(paragraph)
            #expect(native.string == paragraph.replacingOccurrences(of: "*", with: ""))
            native.enumerateAttribute(.link, in: NSRange(location: 0, length: native.length)) { value, range, _ in
                guard let url = value as? URL, let term = StudioTerm(rawValue: url.lastPathComponent) else { return }
                #expect(url.scheme == "conceptstudio-definition" && url.host() == "term")
                #expect(native.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String == term
                    .definition)
                linked.insert(term)
            }
        }
        #expect(linked == Set(StudioTerm.introductory))
    }
}
