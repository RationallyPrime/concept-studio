import AppKit
@testable import ConceptStudio
import SwiftUI
import Testing

@MainActor struct CharacterCutReviewTests {
    /// A sheet can draw before its caller's picture list is set; the review must not read picture 1 of 0.
    @Test func aReviewOpenedWithNoPicturesDrawsInsteadOfTrapping() {
        let host = NSHostingView(rootView: CharacterCutReview(inputs: []) { _ in })
        host.frame = CGRect(x: 0, y: 0, width: 720, height: 420)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width > 0)
    }
}
