@testable import ConceptStudio
import Testing

struct BlindShuffleTests {
    /// Saved fitting exams and LTX comparisons were put in these orders. A new order would mislabel their takes.
    @Test func anOldSeedStillGivesItsOldOrder() {
        var exam = Array(0 ..< 10), comparison = Array(0 ..< 10)
        var fromNumber = BlindShuffle(state: 9), fromText = BlindShuffle(seedText: "plan:9")
        fromNumber.shuffle(&exam)
        fromText.shuffle(&comparison)
        #expect(exam == [3, 2, 1, 9, 7, 5, 0, 6, 4, 8])
        #expect(comparison == [5, 9, 8, 1, 6, 0, 4, 7, 2, 3])
    }
}
