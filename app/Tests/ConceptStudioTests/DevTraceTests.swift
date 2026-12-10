@testable import ConceptStudio
import Foundation
import Testing

struct DevTraceTests {
    @Test func credentialsNeverLeaveInTracedText() {
        let text = "pod rpa_ABCDEF1234567890 hf_abcdefghijkl sk-proj-abcdefghij Bearer abc.def-ghi token=xyz&a=1"
        let clean = DevTrace.scrub(text)
        for secret in ["rpa_ABCDEF", "hf_abcdef", "sk-proj", "abc.def-ghi", "xyz"] {
            #expect(!clean.contains(secret))
        }
        #expect(clean.hasPrefix("pod "))
    }

    @Test func offWithoutTheFlag() throws {
        let defaults = try #require(UserDefaults(suiteName: "DevTraceTests.\(UUID().uuidString)"))
        #expect(!DevTrace.configured(environment: [:], defaults: defaults).enabled)
    }
}
