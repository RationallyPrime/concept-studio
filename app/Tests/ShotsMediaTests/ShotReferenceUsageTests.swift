import PrevisCore
@testable import ShotsMedia
import Testing

extension H3PromptSkillTests {
    @Test func h3ReferenceUsageDistinguishesActionDefinitionsCompanionsWearersAndNeverGuessesFromNames() throws {
        let map = Self.sampleReferenceUsageMap()
        let prompt = Self.sampleStructuredReferencePrompt()
        let keeperWearer = ShotReferenceUsage.WardrobeAssignment(
            outfitSlug: "coat", wearerSlug: "keeper", wearerName: "Keeper", wearerSubjectTag: "<Subject 1>"
        )
        let report = ShotPromptCompiler.referenceUsage(
            prompt: prompt, referenceMap: map, wardrobeAssignments: [keeperWearer], isLongTake: true
        )
        #expect(report.hasApprovedPrompt && report.tagProblems.isEmpty)
        let byID = Dictionary(uniqueKeysWithValues: report.groups.map { ($0.group.id, $0) })
        #expect(byID["keeper:character:1"]?.status == .explicitAction)
        #expect(byID["keeper:character:1"]?.matchedActionTags == ["<Subject 1>"])
        #expect(byID["keeper:audio:1"]?.status == .automaticCompanion)
        #expect(byID["keeper:audio:1"]?.companionOf == "Keeper (<Subject 1>)")
        #expect(byID["keeper:audio:1"]?.isUnaddressed == false)
        #expect(byID["coat:outfit:1"]?.status == .boundWardrobe)
        #expect(byID["coat:outfit:1"]?.wearer?.addressedInAction == true)
        #expect(byID["coat:outfit:1"]?.isUnaddressed == false)
        #expect(byID["walk:video:1"]?.status == .explicitAction)
        #expect(byID["walk:video:1"]?.mediaRoleSummary == "Video · Video")
        // Plain word "kitchen" in action must NOT count as addressing <Picture 4>.
        #expect(byID["kitchen:location:1"]?.status == .definitionOnly)
        #expect(byID["kitchen:location:1"]?.isUnaddressed == true)
        #expect(
            byID["kitchen:location:1"]?.retentionConsequence
                .contains("up to 256 tokens per window") == true
        )
        #expect(
            byID["kitchen:location:1"]?.retentionConsequence
                .contains("if final beat prompts written at freeze do not scope it") == true
        )
        #expect(
            byID["keeper:audio:1"]?.retentionConsequence
                .contains("only in the final windows where Keeper (<Subject 1>) appears") == true
        )
        #expect(byID["guest:character:2"]?.status == .definitionOnly)
        #expect(report.unaddressedGroups.map(\.group.slug) == ["guest", "kitchen"])

        // Reassigning the coat to unaddressed Guest updates wearer participation immediately.
        let guestWearer = ShotReferenceUsage.WardrobeAssignment(
            outfitSlug: "coat", wearerSlug: "guest", wearerName: "Guest", wearerSubjectTag: "<Subject 2>"
        )
        let reassigned = ShotPromptCompiler.referenceUsage(
            prompt: prompt, referenceMap: map, wardrobeAssignments: [guestWearer], isLongTake: true
        )
        let reassignedCoat = try #require(reassigned.groups.first { $0.group.slug == "coat" })
        #expect(reassignedCoat.status == .boundWardrobe)
        #expect(reassignedCoat.wearer?.displayLabel == "Guest (<Subject 2>)")
        #expect(reassignedCoat.wearer?.addressedInAction == false && reassignedCoat.isUnaddressed)
        #expect(
            reassignedCoat.retentionConsequence
                .contains("depends on the final per-window prompts written at freeze")
        )

        // Nonexistent label keeps the existing referenceTagProblems error.
        let broken = ShotPrompt(
            sections: [],
            text: "<Subject 1> visits <Picture 99>.",
            sceneRevision: 1,
            writtenBy: "u"
        )
        let brokenReport = ShotPromptCompiler.referenceUsage(prompt: broken, referenceMap: map)
        #expect(brokenReport.tagProblems.contains { $0.contains("<Picture 99>") })
    }

    @Test func h3ReferenceUsageCountsSharedSoundAndMusicFields() throws {
        let musicMap = ShotReferenceMap(
            groups: [
                .init(
                    slug: "keeper", name: "Keeper", role: .character, roleID: 1,
                    subjectID: 1, subjectTag: "<Subject 1>", tags: ["<Picture 1>"],
                    mediaKinds: [.image], windowTokens: 256
                ),
                .init(
                    slug: "rain", name: "Rain Ambience", role: .audio, roleID: 1,
                    tags: ["<Audio 1>"], mediaKinds: [.audio], windowTokens: 8
                ),
            ],
            pictureCount: 1, videoCount: 0, audioCount: 1, allowRawPromptRequired: true
        )
        let soundPrompt = ShotPrompt(
            sections: [.init(key: "detailed_description", text: "<Subject 1> pauses by the window.")],
            text: "<Subject 1> pauses by the window.",
            sceneRevision: 1,
            writtenBy: "user"
        )
        let withSoundscape = ShotPromptCompiler.referenceUsage(
            prompt: soundPrompt,
            referenceMap: musicMap,
            extraActionTexts: ["Steady rain <Audio 1> tapping on the glass."]
        )
        let rainEntry = try #require(withSoundscape.groups.first { $0.group.slug == "rain" })
        #expect(rainEntry.status == .explicitAction && rainEntry.matchedActionTags == ["<Audio 1>"])
        #expect(withSoundscape.unaddressedGroups.isEmpty)
    }

    private static func sampleReferenceUsageMap() -> ShotReferenceMap {
        ShotReferenceMap(
            groups: [
                .init(
                    slug: "keeper", name: "Keeper", role: .character, roleID: 1,
                    subjectID: 1, subjectTag: "<Subject 1>", tags: ["<Picture 1>"],
                    mediaKinds: [.image], windowTokens: 256
                ),
                .init(
                    slug: "guest", name: "Guest", role: .character, roleID: 2,
                    subjectID: 2, subjectTag: "<Subject 2>", tags: ["<Picture 2>"],
                    mediaKinds: [.image], windowTokens: 256
                ),
                .init(
                    slug: "coat", name: "Wool Coat", role: .outfit, roleID: 1,
                    tags: ["<Picture 3>"], mediaKinds: [.image], windowTokens: 256
                ),
                .init(
                    slug: "kitchen", name: "Kitchen", role: .location, roleID: 1,
                    tags: ["<Picture 4>"], mediaKinds: [.image], windowTokens: 256
                ),
                .init(
                    slug: "walk", name: "Walk Clip", role: .video, roleID: 1,
                    tags: ["<Video 1>"], mediaKinds: [.video], windowTokens: 512
                ),
                .init(
                    slug: "keeper", name: "Keeper", role: .audio, roleID: 1,
                    tags: ["<Audio 1>"], mediaKinds: [.audio], windowTokens: 8
                ),
            ],
            pictureCount: 4, videoCount: 1, audioCount: 1, allowRawPromptRequired: true
        )
    }

    private static func sampleStructuredReferencePrompt() -> ShotPrompt {
        ShotPrompt(
            sections: [
                .init(
                    key: "subject_definitions",
                    text: "<Subject 1> is <Picture 1>. <Subject 2> is <Picture 2>. <Picture 3> is the coat. "
                        + "<Picture 4> is the kitchen. <Video 1> supplies motion. <Audio 1> is voice for <Subject 1>."
                ),
                .init(key: "summary", text: "<Subject 1> crosses the kitchen."),
                .init(key: "retention_analysis", text: "<Subject 1>, <Subject 2>, <Picture 3>, <Picture 4>."),
                .init(
                    key: "detailed_description",
                    text: "<Subject 1> crosses the kitchen following the movement of <Video 1>."
                ),
                .init(key: "overall_soundscape", text: "Soft footsteps on stone."),
                .init(key: "non_diegetic_music", text: "N/A"),
            ],
            text: "", sceneRevision: 1, writtenBy: "user"
        )
    }
}
