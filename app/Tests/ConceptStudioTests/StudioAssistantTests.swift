import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("assistant output contracts")
struct StudioAssistantTests {
    @Test func draftSchemasAreFiniteStrictObjects() {
        checkStrictObjects(BoundaryDraft.schema)
        checkStrictObjects(MappingDraft.schema)
    }

    @Test func finiteDraftsDecodeAndMappingCannotInventTriggers() throws {
        let boundary = try JSONValue(parsing:
            #"""
            {"learn":["facial identity"],"describe":["clothing"],
             "decisions":[{"detail":"jacket","decision":"Describe it"}]}
            """#
        ).decode(BoundaryDraft.self)
        #expect(boundary.decisions.first?.detail == "jacket")
        #expect(boundary.decisions.first?.decision == "Describe it")
        let draft = try JSONValue(parsing:
            #"""
            {"locators":[{"trigger":"NORA7","locator":"left person"},
                         {"trigger":"UNMAPPED","locator":"right person"}]}
            """#
        ).decode(MappingDraft.self)
        #expect(draft.mapping(allowed: ["NORA7"]) == ["NORA7": "left person"])
    }

    @Test func boundaryPrefillFormatsLearnDescribeAndDecisions() {
        let draft = BoundaryDraft(
            learn: ["  distinctive facial identity  ", "", "hairline\nshape"],
            describe: ["clothing ", "  ", "lighting\nand mood"],
            decisions: [
                BoundaryDecision(detail: " jacket ", decision: "Describe it so it can change."),
                BoundaryDecision(detail: "   ", decision: "Ignored blank detail"),
                BoundaryDecision(detail: "scar", decision: "Keep with trigger\nacross poses"),
            ]
        )
        let prefill = BoundaryPrefill(draft)
        #expect(prefill.intent == "distinctive facial identity; hairline shape")
        #expect(prefill.describe == "clothing\nlighting and mood")
        #expect(prefill.decisions == "jacket: Describe it so it can change.\nscar: Keep with trigger across poses")

        let parsed = prefill.decisions.split(separator: "\n").map { line -> (String, String) in
            let parts = line.split(separator: ":", maxSplits: 1)
            return (parts[0].trimmingCharacters(in: .whitespaces), parts[1].trimmingCharacters(in: .whitespaces))
        }
        #expect(parsed.count == 2)
        #expect(parsed[0] == ("jacket", "Describe it so it can change."))
        #expect(parsed[1] == ("scar", "Keep with trigger across poses"))
    }

    @MainActor
    @Test func demoDraftBoundaryPrefillsEditorFields() async throws {
        let preferences = try #require(UserDefaults(suiteName: "StudioAssistantTests.\(UUID())"))
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        session.demoMode = true
        var received: BoundaryPrefill?

        session.draftBoundary(description: "Learn this person's face") { draft in
            received = BoundaryPrefill(draft)
        }
        await session.task?.value

        #expect(received?.intent == "distinctive facial identity")
        #expect(received?.describe == Concept.defaultAttributesToDescribe.joined(separator: "\n"))
        #expect(received?.decisions == "clothing: Describe it so it can change in new images.")
        #expect(session.errorMessage == nil)
    }

    private func checkStrictObjects(_ value: JSONValue) {
        if let object = value.objectValue {
            if object["type"]?.stringValue == "object" {
                #expect(object["additionalProperties"] == .bool(false))
                let required = Set(object["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                #expect(required == Set(object["properties"]?.objectValue?.keys ?? []))
            }
            for (_, child) in object.pairs {
                checkStrictObjects(child)
            }
        } else if let array = value.arrayValue {
            for child in array {
                checkStrictObjects(child)
            }
        }
    }
}
