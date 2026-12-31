import ConceptCore
@testable import ConceptStudio
import Foundation
@testable import ShotsMedia
import Testing

@Suite("assistant output contracts")
struct StudioAssistantTests {
    @Test func draftSchemasAreFiniteStrictObjects() {
        checkStrictObjects(BoundaryDraft.schema)
        checkStrictObjects(MappingDraft.schema)
        checkStrictObjects(ShotBlockingWriter.schema)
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

    @Test func boundaryPrefillFormatsLearnDescribeAndDecisions() throws {
        let draft = BoundaryDraft(
            learn: ["  distinctive facial identity  ", "", "hairline\nshape"],
            describe: ["clothing ", "  ", "lighting\nand mood"],
            decisions: [
                BoundaryDecision(detail: " jacket ", decision: "Describe it so it can change."),
                BoundaryDecision(detail: "   ", decision: "Ignored blank detail"),
                BoundaryDecision(detail: "scar", decision: "Keep with trigger\nacross poses"),
            ]
        )
        var fields = ConceptEditorFields(existing: nil, newTrigger: "NORA7")
        let requested = fields
        let applied = fields.apply(draft, requestedFor: requested)
        #expect(applied)
        let concept = try fields.concept()
        #expect(concept.traitsToLearn == ["distinctive facial identity; hairline shape"])
        #expect(concept.attributesToDescribe == ["clothing", "lighting and mood"])
        #expect(concept.explicitBoundaryDecisions == [
            "jacket": "Describe it so it can change.", "scar": "Keep with trigger across poses",
        ])
    }

    @MainActor
    @Test func demoDraftBoundaryPrefillsEditorFields() async throws {
        let preferences = try #require(UserDefaults(suiteName: "StudioAssistantTests.\(UUID())"))
        let session = makeTestSession(preferences: preferences)
        session.demoMode = true
        var fields = ConceptEditorFields(existing: nil, newTrigger: "NORA7")
        fields.intent = "Learn this person's face"
        let requested = fields
        session.draftBoundary(description: fields.intent) { draft in
            fields.apply(draft, requestedFor: requested)
        }
        await session.task?.value
        let concept = try fields.concept()
        #expect(concept.traitsToLearn == ["distinctive facial identity"])
        #expect(concept.attributesToDescribe == Concept.defaultAttributesToDescribe)
        #expect(concept.explicitBoundaryDecisions == ["clothing": "Describe it so it can change in new images."])
        #expect(session.errorMessage == nil)
    }

    @MainActor
    @Test func lateDraftPreservesEditsMadeDuringTheRequest() async {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(preferences: defaults.defaults)
        session.demoMode = true
        var fields = ConceptEditorFields(existing: nil, newTrigger: "NORA7")
        fields.intent = "Learn this person's face"
        let requested = fields
        var appliedResult: Bool?
        session.draftBoundary(description: fields.intent) { draft in
            let applied = fields.apply(draft, requestedFor: requested)
            appliedResult = applied
            return applied
        }
        fields.intent = "Learn the silhouette"
        fields.describe = "the pose"
        fields.decisions.append(BoundaryDecision(detail: "hat: brim", decision: "Keep"))
        let edited = fields
        await session.task?.value
        #expect(appliedResult == false)
        #expect(fields == edited)
        #expect(session.errorMessage == nil)
        #expect(session.message.isEmpty)
    }

    @MainActor
    @Test func draftedAndEditedDecisionKeysSurviveProjectReopening() async throws {
        let directory = temporaryTestDirectory("boundary-decisions")
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(preferences: defaults.defaults)
        session.project = try StudioProject.create(at: directory)
        var fields = ConceptEditorFields(existing: nil, newTrigger: "HELM7")
        let requested = fields
        let draft = BoundaryDraft(learn: ["helmet"], describe: ["lighting"], decisions: [
            BoundaryDecision(detail: "helmet: visor", decision: "Keep: tinted glass"),
            BoundaryDecision(detail: "helmet: shell", decision: "Describe"),
        ])
        let applied = fields.apply(draft, requestedFor: requested)
        #expect(applied)
        fields.decisions[1].decision = "Describe: colour"
        try session.saveConcept(fields.concept(), replacing: nil)
        let project = try await StudioProject.open(at: directory)
        let reopened = try #require(project.job.concepts.first)
        let expected: OrderedDictionary<String, String> = [
            "helmet: visor": "Keep: tinted glass", "helmet: shell": "Describe: colour",
        ]
        #expect(reopened.explicitBoundaryDecisions == expected)
        let existing = ConceptEditorFields(existing: reopened, newTrigger: "unused")
        #expect(try existing.concept().explicitBoundaryDecisions == expected)
    }

    @Test func duplicateManualBoundaryKeysRequireCorrectionBeforeSaving() {
        var fields = ConceptEditorFields(existing: nil, newTrigger: "HELM7")
        fields.intent = "Learn the helmet"
        fields.decisions = [
            BoundaryDecision(detail: "visor", decision: "Keep"),
            BoundaryDecision(detail: "visor", decision: "Describe"),
        ]
        #expect(throws: StudioError.self) { try fields.concept() }
    }

    @MainActor
    @Test func assistantNoticeUsesOnlyTheCaptioningAccount() {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(preferences: defaults.defaults)
        session.endpointKind = "openai"
        session.openAIUsesChatGPT = true
        #expect(session.assistantProviderNotice == "Uses your ChatGPT plan.")
        session.useCritic = true
        session.criticKind = "openai"
        session.endpointKind = "anthropic"
        #expect(session.assistantProviderNotice.contains("Anthropic Claude"))
        session.endpointKind = "vllm"
        #expect(session.assistantProviderNotice == "Uses your configured captioning server.")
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
