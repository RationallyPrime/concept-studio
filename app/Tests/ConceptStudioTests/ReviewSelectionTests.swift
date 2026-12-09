import AppKit
@testable import ConceptStudio
import Testing

@Suite("review selection and triage")
struct ReviewSelectionTests {
    private let order = ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"]

    @Test func singleClickReplacesSelectionAndSetsAnchor() {
        let single = ReviewSelection(selectedIDs: ["a.jpg"], anchorID: "a.jpg")
        #expect(single.clicking("c.jpg", modifier: .none, in: order)
            == ReviewSelection(selectedIDs: ["c.jpg"], anchorID: "c.jpg"))
        let multi = ReviewSelection(selectedIDs: ["a.jpg", "b.jpg", "c.jpg"], anchorID: "a.jpg")
        #expect(multi.clicking("e.jpg", modifier: .none, in: order)
            == ReviewSelection(selectedIDs: ["e.jpg"], anchorID: "e.jpg"))
    }

    @Test func commandClickTogglesItemsAndSeedsFromVisibleLead() {
        let current = ReviewSelection(selectedIDs: ["a.jpg"], anchorID: "a.jpg")
        let added = current.clicking("d.jpg", modifier: .command, in: order, leadID: "a.jpg")
        #expect(added == ReviewSelection(selectedIDs: ["a.jpg", "d.jpg"], anchorID: "d.jpg"))
        #expect(added.clicking("d.jpg", modifier: .command, in: order, leadID: "a.jpg")
            == ReviewSelection(selectedIDs: ["a.jpg"], anchorID: "d.jpg"))

        let hidden = ReviewSelection(selectedIDs: ["hidden-from-other-filter.jpg"], anchorID: nil)
        #expect(hidden.clicking("c.jpg", modifier: .command, in: order, leadID: "a.jpg")
            == ReviewSelection(selectedIDs: ["a.jpg", "c.jpg"], anchorID: "c.jpg"))
    }

    @Test func shiftClickSelectsForwardAndReverseRangesWhileKeepingAnchor() {
        let current = ReviewSelection(selectedIDs: ["b.jpg"], anchorID: "b.jpg")
        let forward = current.clicking("d.jpg", modifier: .shift, in: order)
        #expect(forward == ReviewSelection(selectedIDs: ["b.jpg", "c.jpg", "d.jpg"], anchorID: "b.jpg"))
        #expect(forward.clicking("a.jpg", modifier: .shift, in: order)
            == ReviewSelection(selectedIDs: ["a.jpg", "b.jpg"], anchorID: "b.jpg"))
    }

    @Test func shiftClickFallsBackToLeadOrClickedItemWhenAnchorIsMissing() {
        let stale = ReviewSelection(selectedIDs: ["stale.jpg"], anchorID: "stale.jpg")
        #expect(stale.clicking("c.jpg", modifier: .shift, in: order, leadID: "a.jpg")
            == ReviewSelection(selectedIDs: ["a.jpg", "b.jpg", "c.jpg"], anchorID: "a.jpg"))
        let empty = ReviewSelection(selectedIDs: [], anchorID: nil)
        #expect(empty.clicking("c.jpg", modifier: .shift, in: order)
            == ReviewSelection(selectedIDs: ["c.jpg"], anchorID: "c.jpg"))
    }

    @Test func modifierFlagsPrioritizeShiftOverCommand() {
        #expect(ReviewSelection.modifier(from: []) == .none)
        #expect(ReviewSelection.modifier(from: [.command]) == .command)
        #expect(ReviewSelection.modifier(from: [.shift]) == .shift)
        #expect(ReviewSelection.modifier(from: [.shift, .command]) == .shift)
    }

    @Test func nextNonFinalAdvancesForwardSkipsFinalAndExcludedAndNeverWraps() {
        #expect(ReviewSelection.nextNonFinal(
            after: "a.jpg",
            order: order,
            finalIDs: ["b.jpg"],
            excludedIDs: ["c.jpg"]
        ) == "d.jpg")

        #expect(ReviewSelection.nextNonFinal(
            after: "d.jpg",
            order: order,
            finalIDs: ["e.jpg"],
            excludedIDs: []
        ) == nil)

        #expect(ReviewSelection.nextNonFinal(
            after: "e.jpg",
            order: order,
            finalIDs: [],
            excludedIDs: []
        ) == nil)

        #expect(ReviewSelection.nextNonFinal(
            after: "missing.jpg",
            order: order,
            finalIDs: [],
            excludedIDs: []
        ) == nil)
    }

    @Test func notFinalFilterMatchesOnlyIncludedNonFinalStates() {
        #expect(ReviewFilter.allCases.contains(.notFinal))
        #expect(ReviewFilter.notFinal.title == "Not final")
        #expect(ReviewFilter.notFinal.matches(.other("Captioned")))
        #expect(ReviewFilter.notFinal.matches(.edited))
        #expect(ReviewFilter.notFinal.matches(.attention("Check trigger")))
        #expect(!ReviewFilter.notFinal.matches(.final))
        #expect(!ReviewFilter.notFinal.matches(.excluded))
    }
}
