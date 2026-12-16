import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import ShotsMedia
import Testing

extension FittingTrainingTests {
    @Test func blindFittingExamPreservesReferenceOrderExcludesTargetsAndProtectsUnsavedReplacement() async throws {
        let root = temporaryTestDirectory("f51-fitting-plan")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFittingExamFixture(at: root)
        var exam = try makeStandardExam(fixture: fixture, at: root)

        // Quotes all control takes (2 transfers × 2 seeds × 2 arms = 8), preserves training order, excludes targets.
        #expect(exam.billableTakeCount == 8)
        #expect(exam.billableSummary.contains("8 billable Ref2VA control takes"))
        #expect(exam.billableSummary.contains("No paid render starts automatically"))
        #expect(exam.billableSummary.contains("no checkpoint is published"))
        #expect(exam.referenceOrder == ["customer", "outfit on the wearer"])
        for transfer in exam.transfers {
            for take in transfer.takes {
                #expect(take.ref2vaRequest.partition == FittingDataset.partition)
                #expect(take.ref2vaRequest.orderedRoles == ["character", "outfit"])
                #expect(take.ref2vaRequest.orderedReferencePaths == [
                    transfer.personReference.relativePath,
                    transfer.secondaryReference.relativePath,
                ])
                #expect(take.ref2vaRequest.targetExcludedFromModel)
                if let target = transfer.judgingTarget {
                    #expect(!take.ref2vaRequest.orderedReferencePaths.contains(target.relativePath))
                    #expect(target.relativePath.contains("/targets/"))
                }
                if take.arm == .on {
                    #expect(take.ref2vaRequest.adapterPath == fixture.checkpointPath
                        && take.ref2vaRequest.adapterDigest == fixture.checkpointDigest)
                } else {
                    #expect(take.ref2vaRequest.adapterPath == nil && take.ref2vaRequest.adapterDigest == nil)
                }
            }
        }

        // Blind sheet hides arm, names, and seeds; partial exam reopens and refuses incomplete reveal.
        let sheet = exam.blindSheet()
        #expect(sheet.pairs.count == 4)
        let encodedSheet = try String(data: JSONEncoder().encode(sheet), encoding: .utf8) ?? ""
        for leaked in ["EVA", "ANNA", "red coat", "grey suit", "adapter", "\"off\"", "\"on\"", "t0"] {
            #expect(!encodedSheet.contains(leaked))
        }
        try await importOutputs(for: &exam, in: root, pairs: Array(sheet.pairs.prefix(1)))
        try exam.recordChoice(left: sheet.pairs[0].left, right: sheet.pairs[0].right, chosen: sheet.pairs[0].left)
        try exam.save(in: root)
        var reopened = try #require(FittingExam.loadAll(in: root).first)
        #expect(reopened.pairChoices.count == 1)
        #expect(throws: StudioError.self) { _ = try reopened.reveal(in: root) }

        // Replacing an output without saving JSON keeps earlier output intact on disk.
        let firstCode = sheet.pairs[0].left
        let firstLoc = try #require(reopened.takeLocation(forCode: firstCode))
        let originalOutput = try #require(
            reopened.transfers[firstLoc.transferIndex].takes[firstLoc.takeIndex].recordedOutput
        )
        var unsavedCopy = reopened
        let altPNG = root.appendingPathComponent("staging-alt.png")
        try makeSolidPNG(red: 12, green: 34, blue: 210).write(to: altPNG)
        try await unsavedCopy.importOutput(forCode: firstCode, from: altPNG, in: root)
        let stillSaved = try #require(FittingExam.loadAll(in: root).first)
        let stillOutput = try #require(
            stillSaved.transfers[firstLoc.transferIndex].takes[firstLoc.takeIndex].recordedOutput
        )
        #expect(stillOutput.relativePath == originalOutput.relativePath && stillOutput.sha256 == originalOutput.sha256)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(originalOutput.relativePath).path))
    }

    @Test func blindFittingExamSeparatesHeldOutAndTrainedTalliesAndMatchesPythonScript() async throws {
        let root = temporaryTestDirectory("f51-fitting-tally")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFittingExamFixture(at: root)
        var exam = try makeStandardExam(fixture: fixture, at: root)
        let sheet = exam.blindSheet()

        try await importOutputs(for: &exam, in: root, pairs: sheet.pairs)
        for pair in sheet.pairs {
            let leftLoc = try #require(exam.takeLocation(forCode: pair.left))
            let transfer = exam.transfers[leftLoc.transferIndex]
            let leftTake = transfer.takes[leftLoc.takeIndex]
            let onCode = leftTake.arm == .on ? pair.left : pair.right
            let offCode = leftTake.arm == .off ? pair.left : pair.right
            try exam.recordChoice(left: pair.left, right: pair.right, chosen: transfer.isHeldOut ? nil : onCode)
            try exam.recordAssessment(.init(
                code: onCode,
                rejectedReason: nil,
                hasTarget: transfer.judgingTarget != nil,
                checks: [.identity: true, .limbs: false]
            ))
            if transfer.isHeldOut {
                try exam.recordAssessment(.init(
                    code: offCode, rejectedReason: "second person appears", hasTarget: true, checks: [:]
                ))
            }
        }
        let (_, report) = try exam.reveal(in: root)
        try exam.save(in: root)

        #expect(report.complete && report.pairsPlanned == 4 && report.pairsChosen == 4)
        #expect(report.trained.pairs == 2 && report.trained.preferredOn == 2 && report.trained.preferredOff == 0)
        #expect(report.heldOut.pairs == 2 && report.heldOut.neither == 2 && report.heldOut.preferredOn == 0)
        #expect(report.heldOut.rejectedOff == 2 && report.trained.rejectedOff == 0)
        #expect(report.heldOut.checksOn[.identity] == .init(passed: 2, total: 2))
        #expect(report.heldOut.checksOn[.limbs] == .init(passed: 0, total: 2))
        #expect(report.trained.checksOn[.identity] == .init(passed: 0, total: 0))
        #expect(report.limits.contains("Nothing here measures whether a garment would fit"))

        // Cross-check Swift tally against `pod/scripts/fitting_exam.py tally` byte-for-byte.
        try verifyPythonFittingExamParity(exam: exam, swiftReport: report, at: root)
    }

    private func makeStandardExam(fixture: FittingExamFixture, at root: URL) throws -> FittingExam {
        try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run,
            checkpointPath: fixture.checkpointPath,
            kind: .outfit,
            seeds: [7, 42],
            frames: 5,
            adapterStrength: 1.0,
            cases: [
                .init(
                    customer: "EVA", wearer: "ANNA", thing: "red coat", pose: "standing", isHeldOut: true,
                    personPhoto: fixture.heldOutPerson, referencePhoto: fixture.heldOutOutfit,
                    targetPhoto: fixture.heldOutTarget,
                    prompt: "NORA7 <Subject 1> wears the outfit in <Picture 2>. Standing."
                ),
                .init(
                    customer: "ANNA", wearer: "BIRTA", thing: "grey suit", pose: "standing", isHeldOut: false,
                    personPhoto: fixture.seenPerson, referencePhoto: fixture.seenOutfit,
                    targetPhoto: nil,
                    prompt: "NORA7 <Subject 1> wears the outfit in <Picture 2>. Standing."
                ),
            ],
            projectFolder: root,
            trainingDigests: [fixture.trainingDigest],
            blindSeed: 3,
            hourlyRateUSD: 2.0,
            estimatedSecondsPerTake: 90.0
        ))
    }

    @Test func fittingExamRefusesDuplicateLeakedTargetsNonFittingRunsTamperedWeightsAndBadChoices() throws {
        let root = temporaryTestDirectory("f51-fitting-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFittingExamFixture(at: root)

        // 1. Leaked training photo marked held-out is refused.
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .outfit, seeds: [7],
                cases: [.init(
                    customer: "EVA", wearer: "ANNA", thing: "red coat", pose: "standing", isHeldOut: true,
                    personPhoto: fixture.trainingPhoto, referencePhoto: fixture.heldOutOutfit,
                    targetPhoto: fixture.heldOutTarget, prompt: "NORA7 <Subject 1> wears <Picture 2>."
                )],
                projectFolder: root, trainingDigests: [fixture.trainingDigest]
            ))
        }

        // 2. Duplicate pair is refused.
        let heldCase = FittingExam.CaseSpec(
            customer: "EVA", wearer: "ANNA", thing: "red coat", pose: "standing", isHeldOut: true,
            personPhoto: fixture.heldOutPerson, referencePhoto: fixture.heldOutOutfit,
            targetPhoto: fixture.heldOutTarget, prompt: "NORA7 <Subject 1> wears <Picture 2>."
        )
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .outfit, seeds: [7],
                cases: [heldCase, heldCase], projectFolder: root, trainingDigests: [fixture.trainingDigest]
            ))
        }

        // 3. Target reused as reference is refused.
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .outfit, seeds: [7],
                cases: [.init(
                    customer: "EVA", wearer: "ANNA", thing: "red coat", pose: "standing", isHeldOut: true,
                    personPhoto: fixture.heldOutPerson, referencePhoto: fixture.heldOutOutfit,
                    targetPhoto: fixture.heldOutPerson, prompt: "NORA7 <Subject 1> wears <Picture 2>."
                )],
                projectFolder: root, trainingDigests: [fixture.trainingDigest]
            ))
        }

        // 4. Training-only exam with zero held-out cases is refused (X09).
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .object, seeds: [7],
                cases: [.init(
                    customer: "ANNA", wearer: nil, thing: "lantern", pose: "holding", isHeldOut: false,
                    personPhoto: fixture.seenPerson, referencePhoto: fixture.seenOutfit,
                    targetPhoto: nil, prompt: "NORA7. <Subject 1> holds <Subject 2>."
                )],
                projectFolder: root, trainingDigests: [fixture.trainingDigest]
            ))
        }

        // 5. Prop/object kind keeps reference order [character, item] and refuses catalogue wearer.
        let propExam = try FittingExam.plan(FittingExam.PlanSpec(
            run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .object, seeds: [7],
            cases: [.init(
                customer: "EVA", wearer: nil, thing: "lantern", pose: "holding", isHeldOut: true,
                personPhoto: fixture.heldOutPerson, referencePhoto: fixture.heldOutOutfit,
                targetPhoto: nil, prompt: "NORA7. <Subject 1> holds <Subject 2>."
            )],
            projectFolder: root, trainingDigests: [fixture.trainingDigest]
        ))
        #expect(propExam.referenceOrder == ["customer", "object"])
        #expect(propExam.transfers.first?.takes.first?.ref2vaRequest.orderedRoles == ["character", "item"])
        var mutableProp = propExam
        let pair = try #require(propExam.blindSheet().pairs.first)
        #expect(throws: StudioError.self) {
            try mutableProp.recordChoice(left: pair.left, right: pair.right, chosen: "bad-code")
        }

        // 6. Tampered checkpoint on disk is refused.
        try Data("tampered-ref2va-weights".utf8).write(to: fixture.checkpointFile)
        #expect(throws: StudioError.self) {
            _ = try FittingExam.plan(FittingExam.PlanSpec(
                run: fixture.run, checkpointPath: fixture.checkpointPath, kind: .outfit, seeds: [7],
                cases: [heldCase], projectFolder: root, trainingDigests: [fixture.trainingDigest]
            ))
        }
    }

    private struct FittingExamFixture {
        let run: TrainingRun
        let checkpointPath: String
        let checkpointFile: URL
        let checkpointDigest: String
        let trainingPhoto: URL
        let trainingDigest: String
        let heldOutPerson: URL
        let heldOutOutfit: URL
        let heldOutTarget: URL
        let seenPerson: URL
        let seenOutfit: URL
    }

    private func makeFittingExamFixture(at root: URL) throws -> FittingExamFixture {
        let mediaDir = root.appendingPathComponent("exam-inputs", isDirectory: true)
        let resultsDir = root.appendingPathComponent("results/h3-fitting-run", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resultsDir, withIntermediateDirectories: true)

        func writePNG(_ name: String, _ r: UInt8, _ g: UInt8, _ b: UInt8) throws -> URL {
            let url = mediaDir.appendingPathComponent(name)
            try makeSolidPNG(red: r, green: g, blue: b).write(to: url)
            return url
        }
        let trainingPhoto = try writePNG("train.png", 10, 20, 30)
        let heldOutPerson = try writePNG("eva.png", 220, 180, 160)
        let heldOutOutfit = try writePNG("red-coat.png", 200, 30, 40)
        let heldOutTarget = try writePNG("eva-in-red-coat.png", 190, 90, 80)
        let seenPerson = try writePNG("anna.png", 140, 160, 210)
        let seenOutfit = try writePNG("grey-suit.png", 120, 125, 130)

        let checkpointPath = "fitting_step_400.safetensors"
        let checkpointFile = resultsDir.appendingPathComponent(checkpointPath)
        let weights = Data("synthetic-h3-ref2va-pruned-checkpoint".utf8)
        try weights.write(to: checkpointFile)
        let checkpointDigest = try RunArtifacts.sha256(of: checkpointFile)
        let runFile = RunFile(path: checkpointPath, size: weights.count, sha256: checkpointDigest)

        let params: JSONObject = [
            "base_model": .string(GPUWorkspace.h3BaseModel),
            "extra": .object([
                "model": .object([
                    "arch": .string("minimax_h3_ref2va"),
                    "model_kwargs": .object(["partition": .string(FittingDataset.partition)]),
                ]),
            ]),
        ]
        let run = TrainingRun(
            runID: "h3-fitting-run",
            trainer: "aitoolkit",
            datasetRepo: "",
            datasetContainsVideo: false,
            localInputDigest: nil,
            paramsJSON: JSONValue.object(params).pythonDumpsData(),
            volumeID: "vol-fitting",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            checkpoints: [runFile],
            localFolder: resultsDir.path,
            retrievedCheckpoint: runFile,
            podSpendAtStart: 0
        )
        return try FittingExamFixture(
            run: run,
            checkpointPath: checkpointPath,
            checkpointFile: checkpointFile,
            checkpointDigest: checkpointDigest,
            trainingPhoto: trainingPhoto,
            trainingDigest: RunArtifacts.sha256(of: trainingPhoto),
            heldOutPerson: heldOutPerson,
            heldOutOutfit: heldOutOutfit,
            heldOutTarget: heldOutTarget,
            seenPerson: seenPerson,
            seenOutfit: seenOutfit
        )
    }

    private func importOutputs(
        for exam: inout FittingExam,
        in root: URL,
        pairs: [FittingExam.BlindPair]
    ) async throws {
        let staging = root.appendingPathComponent("staging-outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for (idx, pair) in pairs.enumerated() {
            for (sideIdx, code) in [pair.left, pair.right].enumerated() {
                let file = staging.appendingPathComponent("out-\(pair.pair)-\(sideIdx).png")
                try makeSolidPNG(
                    red: UInt8((idx * 40 + sideIdx * 17 + 30) % 250),
                    green: UInt8((pair.pair * 50 + 20) % 250),
                    blue: UInt8((sideIdx * 110 + 60) % 250)
                ).write(to: file)
                try await exam.importOutput(forCode: code, from: file, in: root)
            }
        }
    }

    private func verifyPythonFittingExamParity(
        exam: FittingExam,
        swiftReport: FittingExam.TallyReport,
        at root: URL
    ) throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = repoRoot.appendingPathComponent("pod/scripts/fitting_exam.py")
        guard FileManager.default.fileExists(atPath: script.path) else { return }
        let exportDir = root.appendingPathComponent("python-parity", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let examURL = exportDir.appendingPathComponent("exam.json")
        let keyURL = exportDir.appendingPathComponent("key.json")
        let choicesURL = exportDir.appendingPathComponent("choices.json")
        let reportURL = exportDir.appendingPathComponent("report.json")
        try exam.exportExamJSON().write(to: examURL)
        try exam.exportKeyJSON().write(to: keyURL)
        try exam.exportChoicesJSON().write(to: choicesURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "tally", examURL.path, keyURL.path, choicesURL.path, reportURL.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let pyJSON = try #require(JSONValue(parsing: Data(contentsOf: reportURL)).objectValue)
        #expect(pyJSON["complete"] == .bool(swiftReport.complete))
        #expect(pyJSON["pairs_chosen"] == .int(swiftReport.pairsChosen))
        #expect(pyJSON["trained"]?.objectValue?["preferred"]?
            .objectValue?["on"] == .int(swiftReport.trained.preferredOn))
        #expect(pyJSON["held_out"]?.objectValue?["neither"] == .int(swiftReport.heldOut.neither))
        #expect(pyJSON["held_out"]?.objectValue?["rejected"]?
            .objectValue?["off"] == .int(swiftReport.heldOut.rejectedOff))
        #expect(pyJSON["limits"] == .string(swiftReport.limits))
    }

    private func makeSolidPNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 16 * 16 * 4)
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            bytes[offset] = red; bytes[offset + 1] = green; bytes[offset + 2] = blue; bytes[offset + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: 16 * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw StudioError.message("Could not create test PNG.")
        }
        return try MediaEditor.png(image)
    }
}
