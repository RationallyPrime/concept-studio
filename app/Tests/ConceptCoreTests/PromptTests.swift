// Prompt assembly order, job view, task texts and target-concept media variants.
// See docs/CORE-SPEC.md, module `prompt`.

import ConceptCore
import Foundation
import Testing

@Suite("prompt")
struct PromptTests {
    struct Inputs {
        let skill: Skill
        let profile: String
        let job: Job
    }

    static func inputs(policyOverrides: OrderedDictionary<String, String> = [:]) throws -> Inputs {
        let skill = try Skills.load()
        var job = try Fixtures.job()
        job.policyOverrides = policyOverrides
        return try Inputs(skill: skill, profile: skill.profile(job.profile), job: job)
    }

    static func captioner(_ inputs: Inputs, mapping: Job.Mapping) throws -> String {
        try Prompt.captionerInstructions(
            skill: inputs.skill,
            profileText: inputs.profile,
            job: inputs.job,
            mapping: mapping
        )
    }

    static func critic(_ inputs: Inputs, mapping: Job.Mapping) throws -> String {
        try Prompt.criticInstructions(
            skill: inputs.skill,
            profileText: inputs.profile,
            job: inputs.job,
            mapping: mapping
        )
    }

    /// Offset of the first occurrence of `needle`, in unicode scalars.
    static func index(of needle: String, in text: String) throws -> Int {
        let range = try #require(text.range(of: needle), "\(needle) is missing")
        return text.unicodeScalars.distance(from: text.unicodeScalars.startIndex, to: range.lowerBound)
    }

    // MARK: - Ordering and content (test_prompt_assembly)

    @Test("sections come in order: skill, profile, job configuration, task")
    func ordering() throws {
        let inputs = try Self.inputs()
        let text = try Self.captioner(inputs, mapping: ["NORA7": "The only person."])
        let policy = try Self.index(of: "# Core Caption Policy", in: text)
        let shot = try Self.index(of: "[Shot 1]", in: text)
        let configuration = try Self.index(of: "ACTIVE JOB CONFIGURATION", in: text)
        let task = try Self.index(of: "RESPONSE\nReturn one JSON object.", in: text)
        #expect(policy < shot)
        #expect(shot < configuration)
        #expect(configuration < task)
        #expect(text.hasSuffix("describe it generically.\n"))
        #expect(!text.hasSuffix("\n\n"))
    }

    @Test("the job view names only the mapped concepts")
    func jobViewMappedOnly() throws {
        let inputs = try Self.inputs()
        let text = try Self.captioner(inputs, mapping: ["NORA7": "The only person."])
        let jobView = try #require(text.components(separatedBy: "ACTIVE JOB CONFIGURATION").last)
        #expect(jobView.contains("\"NORA7\""))
        #expect(!jobView.contains("IVAN9"))
        #expect(try Fixtures.mappedTriggers(in: text) == ["NORA7"])

        let pair = try Self.captioner(inputs, mapping: Fixtures.pairMapping)
        #expect(try Fixtures.mappedTriggers(in: pair) == ["NORA7", "IVAN9"])
        #expect(pair
            .contains(
                "\"subject_mapping\": {\"NORA7\": \"The woman on the left.\", \"IVAN9\": \"The man on the right.\"}"
            ))
    }

    @Test("the job view is one line, exactly the sample view as Python dumps it")
    func jobViewLine() throws {
        let inputs = try Self.inputs()
        let text = try Self.captioner(inputs, mapping: Fixtures.soloMapping)
        let heading = "\n\nACTIVE JOB CONFIGURATION\n"
        let afterHeading = try #require(text.range(of: heading)).upperBound
        let line = text[afterHeading...].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[0]
        #expect(String(line) == inputs.job.sampleView(mapping: Fixtures.soloMapping).pythonDumps())
        #expect(text.hasSuffix(heading + line + "\n\n" + Prompt.captionerTask + "\n"))
    }

    @Test("the critic text ends with the review task instead of the response task")
    func criticTask() throws {
        let inputs = try Self.inputs()
        let review = try Self.critic(inputs, mapping: ["NORA7": "x"])
        #expect(review.contains("REVIEW TASK"))
        #expect(!review.contains("RESPONSE\n"))
        #expect(review.hasSuffix("the captioner can act on.\n"))

        // Everything before the task is shared with the captioner text.
        let caption = try Self.captioner(inputs, mapping: ["NORA7": "x"])
        let sharedCaption = caption.dropLast(Prompt.captionerTask.count + 1)
        let sharedReview = review.dropLast(Prompt.criticTask.count + 1)
        #expect(sharedCaption == sharedReview)
        #expect(sharedCaption.hasSuffix("\n\n"))
    }

    // MARK: - Target concepts and media kinds

    @Test("every target concept category assembles captioner and critic prompts for stills and video")
    func allTargetConceptsAndMediaKinds() throws {
        let bundledSkill = try Skills.load()
        let exampleSkill = try Skills.load(Fixtures.exampleSkillURL)
        let configurations: [(skill: Skill, profile: String, marker: String)] = try [
            (bundledSkill, bundledSkill.profile("plain"), "# Core Caption Policy"),
            (exampleSkill, exampleSkill.profile("one-line"), "# Glossary"),
        ]
        #expect(TargetConcept.allCases.count == 7)
        for configuration in configurations {
            for target in TargetConcept.allCases {
                let concept = try Concept(trigger: "NORA7", targetConcept: target)
                #expect(!concept.traitsToLearn.isEmpty)
                #expect(!concept.attributesToDescribe.isEmpty)
                let job = try Job(profile: "plain", concepts: [concept])
                let mapping: Job.Mapping = ["NORA7": "The mapped target."]
                for isVideo in [false, true] {
                    let caption = try Prompt.captionerInstructions(
                        skill: configuration.skill,
                        profileText: configuration.profile,
                        job: job,
                        mapping: mapping,
                        isVideo: isVideo
                    )
                    let critic = try Prompt.criticInstructions(
                        skill: configuration.skill,
                        profileText: configuration.profile,
                        job: job,
                        mapping: mapping,
                        isVideo: isVideo
                    )
                    #expect(caption.contains(configuration.marker))
                    #expect(caption.contains("\"target_concept\": \"\(target.rawValue)\""))
                    let expectedEvidence = isVideo ? "attached_target_video" : "attached_target_image"
                    let expectedAudio = isVideo ? "uninspected" : "not_applicable"
                    #expect(caption.contains("\"evidence\": \"\(expectedEvidence)\""))
                    #expect(caption.contains("\"audio_status\": \"\(expectedAudio)\""))
                    #expect(caption.hasSuffix("\n\n" + Prompt.captionerTask + "\n"))
                    #expect(critic.hasSuffix("\n\n" + Prompt.criticTask + "\n"))
                    #expect(caption.dropLast(Prompt.captionerTask.count + 1)
                        == critic.dropLast(Prompt.criticTask.count + 1))
                }
            }
        }
    }

    @Test("surrounding whitespace on the profile does not change the text")
    func profileWhitespaceIsTrimmed() throws {
        let inputs = try Self.inputs()
        let padded = Inputs(skill: inputs.skill, profile: "\n\n  \(inputs.profile)\n\t\n", job: inputs.job)
        let plain = try Self.captioner(inputs, mapping: Fixtures.soloMapping)
        #expect(try Self.captioner(padded, mapping: Fixtures.soloMapping) == plain)
    }

    // MARK: - Policy overrides

    @Test("a policy override is its own section between the profile and the job configuration")
    func policyOverride() throws {
        let inputs = try Self.inputs(policyOverrides: ["tone": "Plain."])
        let text = try Self.captioner(inputs, mapping: Fixtures.soloMapping)
        let section = "# Job policy override: tone\n\nPlain."
        let shot = try Self.index(of: "[Shot 1]", in: text)
        let override = try Self.index(of: section, in: text)
        let configuration = try Self.index(of: "ACTIVE JOB CONFIGURATION", in: text)
        #expect(shot < override)
        #expect(override < configuration)
        #expect(text.contains("\n\n\(section)\n\nACTIVE JOB CONFIGURATION\n"))
        #expect(try Self.critic(inputs, mapping: Fixtures.soloMapping).contains("\n\n\(section)\n\n"))
    }

    @Test("overrides keep job order and their text is stripped")
    func policyOverridesOrderAndTrimming() throws {
        let inputs = try Self.inputs(policyOverrides: ["tone": "  Plain.\n", "second": "\nTwo.\n\n"])
        let text = try Self.captioner(inputs, mapping: Fixtures.soloMapping)
        let expected = [
            "# Job policy override: tone\n\nPlain.",
            "# Job policy override: second\n\nTwo.",
            "ACTIVE JOB CONFIGURATION\n",
        ].joined(separator: "\n\n")
        #expect(text.contains("\n\n" + expected))
    }

    @Test("without overrides the profile runs straight into the job configuration")
    func noOverrides() throws {
        let inputs = try Self.inputs()
        let text = try Self.captioner(inputs, mapping: Fixtures.soloMapping)
        #expect(!text.contains("# Job policy override"))
        let profileEnd = inputs.profile.trimmingCharacters(in: .whitespacesAndNewlines).suffix(40)
        #expect(text.contains("\(profileEnd)\n\nACTIVE JOB CONFIGURATION\n"))
    }

    // MARK: - Constants

    @Test("the task texts are the Python constants, verbatim and without a trailing newline")
    func taskTexts() {
        #expect(Prompt.captionerTask.hasPrefix("RESPONSE\nReturn one JSON object. `caption` is the training text only"))
        #expect(Prompt.captionerTask.hasSuffix("verbatim; describe it generically."))
        #expect(Prompt.criticTask
            .hasPrefix("REVIEW TASK (replaces the captioning task above)\nReview the proposed caption"))
        #expect(Prompt.criticTask.hasSuffix("the captioner can act on."))
        #expect(Prompt.userTurn == "Inspect this exact training target and return the configured JSON object.")
    }

    @Test("the critic user turn quotes the caption after a blank line")
    func criticUserTurn() {
        let caption = Fixtures.h3("A photograph frames NORA7, a woman.")
        #expect(
            Prompt.criticUserTurn(caption: caption)
                == "Review this proposed caption against the attached training target:\n\n" + caption
        )
        #expect(Prompt
            .criticUserTurn(caption: "") == "Review this proposed caption against the attached training target:\n\n")
    }
}
