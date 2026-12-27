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
        let task = try Self.index(of: Prompt.captionerTask, in: text)
        #expect(policy < shot)
        #expect(shot < configuration)
        #expect(configuration < task)
    }

    @Test func h3ShopSignUsesTheSameLetteringRuleForWritingAndReview() throws {
        let skill = try Skills.load()
        var job = try Fixtures.job()
        job.profile = "h3-image"
        let profile = try skill.profile(job.profile)
        let inputs = Inputs(skill: skill, profile: profile, job: job)
        let mapping: Job.Mapping = ["NORA7": "The woman beneath the green shop sign."]
        let prompts = try [
            Self.captioner(inputs, mapping: mapping),
            Self.critic(inputs, mapping: mapping),
            Prompt.regularizationInstructions(
                skill: skill, profile: job.profile, profileText: profile, classNouns: ["woman"]
            ),
        ]
        for text in prompts {
            #expect(text.contains("white block lettering on a green sign above the door"))
            #expect(text.components(separatedBy: "Describe visible lettering generically.").count == 2)
            #expect(!text.contains("Quote every legible word"))
            #expect(!text.contains("visible text in their original language"))
        }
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
        for (trigger, locator) in [("NORA7", "The woman on the left."), ("IVAN9", "The man on the right.")] {
            #expect(pair.contains("\"\(trigger)\": \"\(locator)\""), "the model must be told who \(trigger) is")
        }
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
}
