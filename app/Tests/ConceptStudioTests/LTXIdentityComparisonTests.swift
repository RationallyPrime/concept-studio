import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

extension LTXAdapterTests {
    @Test func heldOutLTXComparisonBlindsControlsSeparatesHumanVerdictAndReopensRepeatableReveal() throws {
        let root = temporaryTestDirectory("f44-complete-review")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeHeldOutFixture(at: root, localInputDigest: "verified-local-digest-001")

        var comparison = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
            run: fixture.run,
            checkpointPath: fixture.checkpointPath,
            trigger: "NORA7",
            promptWithTrigger: "NORA7 turns toward the kitchen doorway in morning light and says \"Komdu inn.\"",
            promptWithoutTrigger: "A woman turns toward the kitchen doorway in morning light and says \"Komdu inn.\"",
            seeds: [42, 117, 831],
            frames: 121,
            canvas: ShotCanvas(width: 768, height: 512),
            adapterStrength: 1.0,
            heldOutFiles: [fixture.heldOutPhoto],
            projectFolder: root,
            knownTrainingDigests: [fixture.trainingPhotoDigest],
            verifiedTrainingInputDigest: "verified-local-digest-001",
            blindShuffleSeed: 77
        ))

        #expect(comparison.billableClipCount == 9)
        #expect(comparison.billableSummary.contains("9 billable clips"))
        #expect(comparison.billableSummary.contains("No paid render starts automatically"))
        #expect(comparison.hasCompleteControlGroup)
        #expect(comparison.hasDistinctPresentationCodes)
        #expect(comparison.checkpointDigest == fixture.checkpointDigest)
        #expect(comparison.trainingProvenance.isVerified)
        try comparison.verifyControlAlignment()

        // Blind sheet hides arm, adapter, trigger, and prompt until a human verdict is saved.
        let sheet = comparison.blindSheet()
        #expect(sheet.groups.map(\.seed) == [42, 117, 831])
        let allBlindCodes = sheet.groups.flatMap { $0.entries.map(\.presentationCode) }
        #expect(allBlindCodes.count == 9 && Set(allBlindCodes).count == 9)
        for code in allBlindCodes {
            #expect(!code.contains("off") && !code.contains("on") && !code.contains("noTrigger"))
            #expect(!code.contains("NORA7"))
        }
        #expect(throws: StudioError.self) { _ = try comparison.reveal() }

        // A seed choice with zero recorded clips must refuse any conclusive verdict.
        let prematureVerdict = makeHumanVerdict(from: sheet)
        #expect(throws: StudioError.self) { try comparison.recordHumanVerdict(prematureVerdict, in: root) }

        // Import clips with treatment-revealing filenames via the app's importOutput path; blind paths stay opaque.
        try importSyntheticOutputs(for: &comparison, in: root)
        #expect(comparison.evidenceStatus(in: root) == .complete)
        for entry in comparison.blindSheet().groups.flatMap(\.entries) {
            let rel = try #require(entry.recordedOutput?.relativePath)
            #expect(rel.hasSuffix("/\(entry.presentationCode).mp4"))
            #expect(!rel.contains("adapter") && !rel.contains("noTrigger") && !rel.contains("baseline"))
        }

        // Automated scores stay strictly separate and never populate or unlock human verdict/reveal.
        let seed42Entries = try #require(sheet.groups.first(where: { $0.seed == 42 })?.entries)
        try comparison.recordAutomatedScore(LTXIdentityComparison.AutomatedScore(
            presentationCode: seed42Entries[0].presentationCode,
            metricName: "ArcFace",
            score: 0.51,
            ceilingScore: 0.54,
            measuredAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        #expect(comparison.humanVerdict == nil)
        #expect(throws: StudioError.self) { _ = try comparison.reveal() }

        // Record human verdict choosing a different code than the automated metric, then save & reopen.
        let verdict = makeHumanVerdict(from: sheet)
        try comparison.recordHumanVerdict(verdict, in: root)
        let firstReveal = try comparison.reveal()
        try comparison.save(in: root)

        let reopenedAll = try LTXIdentityComparison.loadAll(in: root)
        #expect(reopenedAll.count == 1)
        let reopened = try #require(reopenedAll.first)
        #expect(reopened.checkpointDigest == fixture.checkpointDigest)
        #expect(reopened.hasCompleteControlGroup && reopened.hasDistinctPresentationCodes)
        #expect(reopened.humanVerdict == verdict)
        #expect(reopened.effectiveDecision(in: root) == .adoptForCast)
        #expect(reopened.automatedScores.first?.presentationCode == seed42Entries[0].presentationCode)
        #expect(reopened.humanVerdict?.seedChoices[42] == .preferred(code: seed42Entries[1].presentationCode))
        #expect(reopened.evidenceStatus(in: root) == .complete)

        let reopenedReveal = try reopened.reveal()
        #expect(reopenedReveal == firstReveal && reopenedReveal.count == 9)
        for seed in [42, 117, 831] {
            #expect(Set(reopenedReveal.filter { $0.seed == seed }.map(\.arm)) == [.off, .on, .noTrigger])
        }
        #expect(reopenedReveal.allSatisfy { $0.checkpointDigest == fixture.checkpointDigest })
    }

    private func importSyntheticOutputs(
        for comparison: inout LTXIdentityComparison,
        in root: URL
    ) throws {
        let externalStaging = root.appendingPathComponent("external-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: externalStaging, withIntermediateDirectories: true)
        for clip in comparison.clips {
            let revealingName = "seed\(clip.seed)-adapter-\(clip.arm.rawValue)-baseline.mp4"
            let source = externalStaging.appendingPathComponent(revealingName)
            try Data("synthetic-ltx-clip-\(clip.presentationCode)".utf8).write(to: source)
            try comparison.importOutput(forCode: clip.presentationCode, from: source, in: root)
        }
    }

    private func makeHumanVerdict(from sheet: LTXIdentityComparison.BlindSheet) -> LTXIdentityComparison.HumanVerdict {
        var choices: [Int: LTXIdentityComparison.SeedChoice] = [:]
        for group in sheet.groups {
            let picked = group.seed == 42 ? group.entries[1].presentationCode : group.entries[0].presentationCode
            choices[group.seed] = .preferred(code: picked)
        }
        return LTXIdentityComparison.HumanVerdict(
            seedChoices: choices,
            bleedObservedCodes: [],
            decision: .adoptForCast,
            notes: "Clean jawline and doorway turn; no bleed on neutral prompt.",
            recordedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
    }

    @Test func refusesExactTrainingFileReuseModifiedCheckpointAndLeakedTrigger() throws {
        let root = temporaryTestDirectory("f44-refusals")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeHeldOutFixture(at: root, localInputDigest: "verified-local-digest-002")

        // 1. Direct training file inside project/images/ is refused.
        #expect(throws: StudioError.self) {
            _ = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
                run: fixture.run,
                checkpointPath: fixture.checkpointPath,
                trigger: "NORA7",
                promptWithTrigger: "NORA7 walks down the corridor.",
                promptWithoutTrigger: "A woman walks down the corridor.",
                seeds: [42],
                heldOutFiles: [fixture.trainingPhoto],
                projectFolder: root,
                knownTrainingDigests: [fixture.trainingPhotoDigest],
                verifiedTrainingInputDigest: "verified-local-digest-002"
            ))
        }

        // 2. Exact byte-for-byte copy of a training file placed outside images/ is also refused.
        let disguisedCopy = root.appendingPathComponent("holdout/disguised-training-copy.png")
        try FileManager.default.copyItem(at: fixture.trainingPhoto, to: disguisedCopy)
        #expect(throws: StudioError.self) {
            _ = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
                run: fixture.run,
                checkpointPath: fixture.checkpointPath,
                trigger: "NORA7",
                promptWithTrigger: "NORA7 walks down the corridor.",
                promptWithoutTrigger: "A woman walks down the corridor.",
                seeds: [42],
                heldOutFiles: [disguisedCopy],
                projectFolder: root,
                knownTrainingDigests: [fixture.trainingPhotoDigest],
                verifiedTrainingInputDigest: "verified-local-digest-002"
            ))
        }

        // 3. Trigger leaked into the no-trigger bleed prompt is refused.
        #expect(throws: StudioError.self) {
            _ = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
                run: fixture.run,
                checkpointPath: fixture.checkpointPath,
                trigger: "NORA7",
                promptWithTrigger: "NORA7 walks down the corridor.",
                promptWithoutTrigger: "NORA7 stands in a neutral corridor.",
                seeds: [42],
                heldOutFiles: [fixture.heldOutPhoto],
                projectFolder: root,
                knownTrainingDigests: [fixture.trainingPhotoDigest],
                verifiedTrainingInputDigest: "verified-local-digest-002"
            ))
        }

        // 4. Modified checkpoint bytes on disk are refused.
        try Data("tampered-weights".utf8).write(to: fixture.checkpointFile)
        #expect(throws: StudioError.self) {
            _ = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
                run: fixture.run,
                checkpointPath: fixture.checkpointPath,
                trigger: "NORA7",
                promptWithTrigger: "NORA7 walks down the corridor.",
                promptWithoutTrigger: "A woman walks down the corridor.",
                seeds: [42],
                heldOutFiles: [fixture.heldOutPhoto],
                projectFolder: root,
                knownTrainingDigests: [fixture.trainingPhotoDigest],
                verifiedTrainingInputDigest: "verified-local-digest-002"
            ))
        }
    }

    @Test func flagsUnknownTrainingProvenanceMissingArmsAndAlteredOutputAsInconclusive() throws {
        let root = temporaryTestDirectory("f44-inconclusive")
        defer { try? FileManager.default.removeItem(at: root) }
        let clipsDir = root.appendingPathComponent("results/recorded-clips", isDirectory: true)
        try FileManager.default.createDirectory(at: clipsDir, withIntermediateDirectories: true)

        // Case A: Remote Hub dataset (localInputDigest == nil) -> unknown provenance -> inconclusive even if full.
        let remoteFixture = try makeHeldOutFixture(at: root, localInputDigest: nil)
        var remoteComparison = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
            run: remoteFixture.run,
            checkpointPath: remoteFixture.checkpointPath,
            trigger: "NORA7",
            promptWithTrigger: "NORA7 sits beside a sunny kitchen window.",
            promptWithoutTrigger: "A woman sits beside a sunny kitchen window.",
            seeds: [42],
            heldOutFiles: [remoteFixture.heldOutPhoto],
            projectFolder: root
        ))
        #expect(!remoteComparison.trainingProvenance.isVerified)
        for (index, clip) in remoteComparison.clips.enumerated() {
            let file = clipsDir.appendingPathComponent("remote-\(index).mp4")
            try Data("clip-\(clip.presentationCode)".utf8).write(to: file)
            try remoteComparison.recordOutput(forCode: clip.presentationCode, fileURL: file, in: root)
        }
        let remoteStatus = remoteComparison.evidenceStatus(in: root)
        #expect(!remoteStatus.isComplete)
        #expect(remoteStatus.reasons.contains { $0.contains("Training provenance is unknown") })
        let remoteSeedChoice = try #require(remoteComparison.blindSheet().groups.first?.entries.first?.presentationCode)
        #expect(throws: StudioError.self) {
            try remoteComparison.recordHumanVerdict(
                .init(seedChoices: [42: .preferred(code: remoteSeedChoice)], decision: .adoptForCast),
                in: root
            )
        }

        // Case B: Verified local provenance, but no-trigger arm is missing -> blind reason hides arm/filename.
        let localRoot = temporaryTestDirectory("f44-missing-arm")
        defer { try? FileManager.default.removeItem(at: localRoot) }
        let localFixture = try makeHeldOutFixture(at: localRoot, localInputDigest: "verified-local-digest-003")
        var partial = try LTXIdentityComparison.plan(LTXIdentityComparison.PlanSpec(
            run: localFixture.run,
            checkpointPath: localFixture.checkpointPath,
            trigger: "NORA7",
            promptWithTrigger: "NORA7 sits beside a sunny kitchen window.",
            promptWithoutTrigger: "A woman sits beside a sunny kitchen window.",
            seeds: [42],
            heldOutFiles: [localFixture.heldOutPhoto],
            projectFolder: localRoot,
            knownTrainingDigests: [localFixture.trainingPhotoDigest],
            verifiedTrainingInputDigest: "verified-local-digest-003"
        ))
        let localClips = localRoot.appendingPathComponent("results/recorded-clips", isDirectory: true)
        try FileManager.default.createDirectory(at: localClips, withIntermediateDirectories: true)
        var recordedFileByArm: [LTXIdentityComparison.Arm: URL] = [:]
        for clip in partial.clips where clip.arm != .noTrigger {
            let file = localClips.appendingPathComponent("\(clip.arm.rawValue).mp4")
            try Data("clip-\(clip.presentationCode)".utf8).write(to: file)
            try partial.recordOutput(forCode: clip.presentationCode, fileURL: file, in: localRoot)
            recordedFileByArm[clip.arm] = file
        }
        let noTriggerClip = try #require(partial.clips.first { $0.arm == .noTrigger })
        let missingArmStatus = partial.evidenceStatus(in: localRoot)
        #expect(!missingArmStatus.isComplete)
        #expect(missingArmStatus.reasons.contains { $0.contains(noTriggerClip.presentationCode) })
        let combinedMissing = missingArmStatus.reasons.joined(separator: " ")
        #expect(!combinedMissing.contains("No-trigger") && !combinedMissing.contains("Adapter")
            && !combinedMissing.contains("noTrigger") && !combinedMissing.contains(".mp4"))

        // Completing the third arm allows a conclusive verdict; mutating bytes on disk invalidates it on reopen.
        let noTriggerFile = localClips.appendingPathComponent("noTrigger.mp4")
        try Data("clip-\(noTriggerClip.presentationCode)".utf8).write(to: noTriggerFile)
        try partial.recordOutput(forCode: noTriggerClip.presentationCode, fileURL: noTriggerFile, in: localRoot)
        #expect(partial.evidenceStatus(in: localRoot) == .complete)
        let pickedCode = try #require(partial.blindSheet().groups.first?.entries.first?.presentationCode)
        try partial.recordHumanVerdict(
            .init(seedChoices: [42: .preferred(code: pickedCode)], decision: .adoptForCast), in: localRoot
        )
        try partial.save(in: localRoot)

        let offFile = try #require(recordedFileByArm[.off])
        try Data("corrupted-bytes".utf8).write(to: offFile)
        let reopenedTampered = try #require(LTXIdentityComparison.loadAll(in: localRoot).first)
        let tamperedStatus = reopenedTampered.evidenceStatus(in: localRoot)
        #expect(!tamperedStatus.isComplete)
        #expect(tamperedStatus.reasons.contains { $0.contains("changed on disk") })
        #expect(!tamperedStatus.reasons.joined(separator: " ").contains("No adapter"))
        #expect(reopenedTampered.effectiveDecision(in: localRoot) == .inconclusive)
    }

    private struct HeldOutFixture {
        let run: TrainingRun
        let checkpointPath: String
        let checkpointFile: URL
        let checkpointDigest: String
        let trainingPhoto: URL
        let trainingPhotoDigest: String
        let heldOutPhoto: URL
    }

    private func makeHeldOutFixture(at root: URL, localInputDigest: String?) throws -> HeldOutFixture {
        let imagesDir = root.appendingPathComponent("images", isDirectory: true)
        let holdoutDir = root.appendingPathComponent("holdout", isDirectory: true)
        let resultsDir = root.appendingPathComponent("results/nora-ltx", isDirectory: true)
        for dir in [imagesDir, holdoutDir, resultsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let trainingPhoto = imagesDir.appendingPathComponent("train-01.png")
        try Data("training-photo-pixels".utf8).write(to: trainingPhoto)
        let trainingDigest = try RunArtifacts.sha256(of: trainingPhoto)

        let heldOutPhoto = holdoutDir.appendingPathComponent("unseen-01.png")
        try Data("unseen-heldout-pixels".utf8).write(to: heldOutPhoto)

        let checkpointPath = "nora_step_400.safetensors"
        let checkpointFile = resultsDir.appendingPathComponent(checkpointPath)
        let weights = Data("synthetic-ltx-2.5-checkpoint".utf8)
        try weights.write(to: checkpointFile)
        let checkpointDigest = try RunArtifacts.sha256(of: checkpointFile)
        let runFile = RunFile(path: checkpointPath, size: weights.count, sha256: checkpointDigest)

        let run = TrainingRun(
            runID: "nora-ltx",
            trainer: "ltx",
            datasetRepo: localInputDigest == nil ? "artist/nora-remote-ds" : "direct-local",
            datasetContainsVideo: false,
            localInputDigest: localInputDigest,
            paramsJSON: JSONValue.object(["base_model": .string("Lightricks/LTX-2.5")]).pythonDumpsData(),
            volumeID: "vol-fixture",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            checkpoints: [runFile],
            localFolder: resultsDir.path,
            retrievedCheckpoint: runFile,
            podSpendAtStart: 0
        )
        return HeldOutFixture(
            run: run,
            checkpointPath: checkpointPath,
            checkpointFile: checkpointFile,
            checkpointDigest: checkpointDigest,
            trainingPhoto: trainingPhoto,
            trainingPhotoDigest: trainingDigest,
            heldOutPhoto: heldOutPhoto
        )
    }
}
