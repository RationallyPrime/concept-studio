import AppKit
@testable import ConceptStudio
import Testing

@Suite("review selection and triage")
struct ReviewSelectionTests {
    private let order = ["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"]

    @Test func singleClickReplacesSelectionAndSetsAnchor() {
        let fromSingle = ReviewSelection.apply(
            click: "c.jpg",
            modifier: .none,
            order: order,
            current: ["a.jpg"],
            anchor: "a.jpg"
        )
        #expect(fromSingle == ReviewSelection(selectedIDs: ["c.jpg"], anchorID: "c.jpg"))

        let fromMulti = ReviewSelection.apply(
            click: "e.jpg",
            modifier: .none,
            order: order,
            current: ["a.jpg", "b.jpg", "c.jpg"],
            anchor: "a.jpg"
        )
        #expect(fromMulti == ReviewSelection(selectedIDs: ["e.jpg"], anchorID: "e.jpg"))
    }

    @Test func commandClickTogglesItemsAndSeedsFromVisibleLead() {
        let added = ReviewSelection.apply(
            click: "d.jpg",
            modifier: .command,
            order: order,
            current: ["a.jpg"],
            anchor: "a.jpg",
            leadID: "a.jpg"
        )
        #expect(added == ReviewSelection(selectedIDs: ["a.jpg", "d.jpg"], anchorID: "d.jpg"))

        let removed = ReviewSelection.apply(
            click: "d.jpg",
            modifier: .command,
            order: order,
            current: added.selectedIDs,
            anchor: added.anchorID,
            leadID: "a.jpg"
        )
        #expect(removed == ReviewSelection(selectedIDs: ["a.jpg"], anchorID: "d.jpg"))

        let seededFromLead = ReviewSelection.apply(
            click: "c.jpg",
            modifier: .command,
            order: order,
            current: ["hidden-from-other-filter.jpg"],
            anchor: nil,
            leadID: "a.jpg"
        )
        #expect(seededFromLead == ReviewSelection(selectedIDs: ["a.jpg", "c.jpg"], anchorID: "c.jpg"))
    }

    @Test func shiftClickSelectsForwardAndReverseRangesWhileKeepingAnchor() {
        let forward = ReviewSelection.apply(
            click: "d.jpg",
            modifier: .shift,
            order: order,
            current: ["b.jpg"],
            anchor: "b.jpg"
        )
        #expect(forward == ReviewSelection(selectedIDs: ["b.jpg", "c.jpg", "d.jpg"], anchorID: "b.jpg"))

        let reverse = ReviewSelection.apply(
            click: "a.jpg",
            modifier: .shift,
            order: order,
            current: forward.selectedIDs,
            anchor: forward.anchorID
        )
        #expect(reverse == ReviewSelection(selectedIDs: ["a.jpg", "b.jpg"], anchorID: "b.jpg"))
    }

    @Test func shiftClickFallsBackToLeadOrClickedItemWhenAnchorIsMissing() {
        let fromLead = ReviewSelection.apply(
            click: "c.jpg",
            modifier: .shift,
            order: order,
            current: ["stale.jpg"],
            anchor: "stale.jpg",
            leadID: "a.jpg"
        )
        #expect(fromLead == ReviewSelection(selectedIDs: ["a.jpg", "b.jpg", "c.jpg"], anchorID: "a.jpg"))

        let noAnchorOrLead = ReviewSelection.apply(
            click: "c.jpg",
            modifier: .shift,
            order: order,
            current: [],
            anchor: nil,
            leadID: nil
        )
        #expect(noAnchorOrLead == ReviewSelection(selectedIDs: ["c.jpg"], anchorID: "c.jpg"))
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
