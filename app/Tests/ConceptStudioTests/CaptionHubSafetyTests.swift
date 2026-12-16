import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

extension CaptionCommandTests {
    @Test func nestedPullAndWriteBackPreserveRepoRelativeSidecarsAndSkipNoOpCommits() async throws {
        let root = temporaryTestDirectory("caption-cli-nested")
        defer { try? FileManager.default.removeItem(at: root) }
        let pngA = try makePNGBytes(red: 180)
        let pngB = try makePNGBytes(red: 90)
        let rowA = MetadataRow(fileName: "a/shot.png", caption: "Original A for NORA7.")
        let rowB = MetadataRow(fileName: "b/shot.png", caption: "Original B for NORA7.")
        let hub = MockHubTransport(
            isPrivate: true,
            files: [
                "a/shot.png": pngA,
                "b/shot.png": pngB,
                "metadata.jsonl": ImageFolderMetadata.serialize([rowA, rowB]),
            ]
        )
        let runtime = offlineRuntime(environment: ["HF_TOKEN": "hf_test_token"], hubTransport: hub)
        let pullDir = root.appendingPathComponent("pulled", isDirectory: true)

        // 1. Pull writes repo-relative a/shot.txt and b/shot.txt distinctly (both remote records are nil).
        _ = try await CaptionCommand.run(
            ["hf", "pull", "--repo", "artist/nested-set", "--to", pullDir.path], runtime: runtime
        )
        #expect(try String(contentsOf: pullDir.appendingPathComponent("a/shot.txt"), encoding: .utf8)
            == "Original A for NORA7.")
        #expect(try String(contentsOf: pullDir.appendingPathComponent("b/shot.txt"), encoding: .utf8)
            == "Original B for NORA7.")

        // 1b. Immediate write-back before editing either .txt makes ZERO updates and ZERO commits,
        //     without synthesizing human-final records for nil remote records!
        let immediateWB = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/nested-set"], runtime: runtime
        )
        let immediateJSON = try parseObject(immediateWB)
        #expect(immediateJSON["updated"] == .int(0) && immediateJSON["pushed"] == .bool(false))
        #expect(await hub.committedPaths.isEmpty)

        // 2. Pull without --overwrite does NOT overwrite existing local media bytes!
        let localEditedImage = try makePNGBytes(red: 42)
        try localEditedImage.write(to: pullDir.appendingPathComponent("a/shot.png"))
        let repeatPull = try await CaptionCommand.run(
            ["hf", "pull", "--repo", "artist/nested-set", "--to", pullDir.path], runtime: runtime
        )
        let repeatJSON = try parseObject(repeatPull)
        #expect(repeatJSON["skippedExistingMedia"] == .array([.string("a/shot.png"), .string("b/shot.png")]))
        #expect(try Data(contentsOf: pullDir.appendingPathComponent("a/shot.png")) == localEditedImage)

        // 3. Editing ONLY a/shot.txt writes back exactly 1 update while b/shot.png retains its nil record!
        try Data("Edited nested A for NORA7.".utf8).write(to: pullDir.appendingPathComponent("a/shot.txt"))
        let noPushOut = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/nested-set", "--no-push"],
            runtime: runtime
        )
        let noPushJSON = try parseObject(noPushOut)
        #expect(noPushJSON["updated"] == .int(1) && noPushJSON["pushed"] == .bool(false))
        #expect(await hub.committedPaths.isEmpty)

        let pushOut = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/nested-set"], runtime: runtime
        )
        let pushJSON = try parseObject(pushOut)
        #expect(pushJSON["updated"] == .int(1) && pushJSON["pushed"] == .bool(true))
        let rows = try ImageFolderMetadata.parse(#require(await hub.committedFileBytes["metadata.jsonl"]))
        let byPath = Dictionary(uniqueKeysWithValues: rows.map { ($0.fileName, $0) })
        #expect(byPath["a/shot.png"]?.caption == "Edited nested A for NORA7.")
        #expect(byPath["a/shot.png"]?.record?.isHumanFinal == true)
        #expect(byPath["b/shot.png"]?.caption == "Original B for NORA7.")
        #expect(byPath["b/shot.png"]?.record == nil)

        // 4. Editing b/shot.txt next updates b/shot.png; repeating with no changes skips committing.
        try Data("Edited nested B for NORA7.".utf8).write(to: pullDir.appendingPathComponent("b/shot.txt"))
        _ = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/nested-set"], runtime: runtime
        )
        let afterRows = try ImageFolderMetadata.parse(#require(await hub.committedFileBytes["metadata.jsonl"]))
        let afterByPath = Dictionary(uniqueKeysWithValues: afterRows.map { ($0.fileName, $0.caption) })
        #expect(afterByPath["a/shot.png"] == "Edited nested A for NORA7.")
        #expect(afterByPath["b/shot.png"] == "Edited nested B for NORA7.")

        let beforeCommits = await hub.committedPaths.count
        let noopOut = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/nested-set"], runtime: runtime
        )
        let noopJSON = try parseObject(noopOut)
        #expect(noopJSON["updated"] == .int(0) && noopJSON["pushed"] == .bool(false))
        #expect(await hub.committedPaths.count == beforeCommits)
    }

    @Test func refusesNestedMetadataAndCollidingStemsBeforeModelOrCommit() async throws {
        let root = temporaryTestDirectory("caption-cli-collisions")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pngBytes = try makePNGBytes()

        // 1. Nested metadata.jsonl is refused before committing root metadata.
        let nestedMetaHub = MockHubTransport(
            isPrivate: true,
            files: ["train/a.png": pngBytes, "train/metadata.jsonl": Data()]
        )
        let localDir = root.appendingPathComponent("local", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["hf", "write-back", "--images", localDir.path, "--repo", "artist/nested-meta"],
                runtime: offlineRuntime(environment: ["HF_TOKEN": "hf_test_token"], hubTransport: nestedMetaHub)
            )
        }
        #expect(await nestedMetaHub.committedPaths.isEmpty)

        // 2. Same-directory colliding stems (shot.png + shot.jpg) refused on pull;
        //    cross-directory colliding stems (a/shot.png + b/shot.png) refused on --repo -> flat --out.
        let sameDirCollide = MockHubTransport(
            isPrivate: true, files: ["a/shot.png": pngBytes, "a/shot.jpg": pngBytes]
        )
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["hf", "pull", "--repo", "artist/collide", "--to", localDir.path],
                runtime: offlineRuntime(hubTransport: sameDirCollide)
            )
        }

        let crossDirHub = MockHubTransport(
            isPrivate: true, files: ["a/shot.png": pngBytes, "b/shot.png": pngBytes]
        )
        let jobURL = try writeSampleJob(at: root, profile: "ltx-image", samples: [
            "a/shot.png": ["NORA7": "First."], "b/shot.png": ["NORA7": "Second."],
        ])
        let flatOut = root.appendingPathComponent("flat-out", isDirectory: true)
        let unusedModel = ScriptedCaptionModel(replies: [])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                [
                    "run", jobURL.path, "--repo", "artist/cross", "--out", flatOut.path,
                    "--endpoint", "google:fake-captioner",
                ],
                runtime: offlineRuntime(hubTransport: crossDirHub, model: unusedModel)
            )
        }
        #expect(await unusedModel.callCount == 0)
    }

    @Test func refusesSymlinkParentEscapeAndNonEmptyToRepoDestination() async throws {
        let root = temporaryTestDirectory("caption-cli-symlink-torepo")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pngBytes = try makePNGBytes()
        let unusedModel = ScriptedCaptionModel(replies: [])

        // 1. Pre-existing symlinked intermediate directory pointing outside pull destination is refused!
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        let pullDest = root.appendingPathComponent("pull-symlink", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pullDest, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: pullDest.appendingPathComponent("train"), withDestinationURL: outside
        )
        let symlinkHub = MockHubTransport(isPrivate: true, files: ["train/a.png": pngBytes])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["hf", "pull", "--repo", "artist/symlink", "--to", pullDest.path],
                runtime: offlineRuntime(hubTransport: symlinkHub)
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)

        // 2. --to-repo refuses an existing non-empty dataset so unrelated images/captions cannot be clobbered!
        let localImages = root.appendingPathComponent("src-images", isDirectory: true)
        try FileManager.default.createDirectory(at: localImages, withIntermediateDirectories: true)
        try pngBytes.write(to: localImages.appendingPathComponent("a.png"))
        let existingTarget = MockHubTransport(
            isPrivate: true,
            files: ["existing.png": pngBytes, "metadata.jsonl": ImageFolderMetadata.serialize([])]
        )
        let localJob = try writeSampleJob(at: root, profile: "ltx-image", samples: [
            "a.png": ["NORA7": "Solo."],
        ])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                [
                    "run", localJob.path, "--images", localImages.path,
                    "--to-repo", "artist/existing-target", "--endpoint", "google:fake-captioner",
                ],
                runtime: offlineRuntime(
                    environment: ["HF_TOKEN": "hf_test_token"],
                    hubTransport: existingTarget,
                    model: unusedModel
                )
            )
        }
        #expect(await existingTarget.committedPaths.isEmpty)
        #expect(await unusedModel.callCount == 0)
    }
}
