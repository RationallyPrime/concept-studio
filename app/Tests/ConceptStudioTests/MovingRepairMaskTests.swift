import ConceptCore
@testable import ConceptStudio
import Foundation
import ImageIO
import Testing

extension TakeRepairTests {
    @Test func movingRepairKeepsTheExactApprovedFramesAfterReopenAndRetry() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Sleeve")
        let shot = try #require(scene.shots.first?.id)
        let parent = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: 124
        )
        let output = try #require(parent.completedMovie)
        let frames = 95 ..< 107
        var mask = RepairMask(sourceDigest: output.digest, width: 32, height: 32, frames: frames)
        var hand = RepairMaskRegion()
        for frame in frames {
            let x = CGFloat(frame - 94) + 0.5
            let y: CGFloat = frame == 101 ? 16 : 4
            mask.change.draw([
                CGPoint(x: x, y: y), CGPoint(x: x + 8, y: y),
                CGPoint(x: x + 8, y: y + 10), CGPoint(x: x, y: y + 10),
            ], at: frame)
            hand.draw([CGPoint(x: 4, y: 3), CGPoint(x: 15, y: 3), CGPoint(x: 15, y: 9), CGPoint(x: 4, y: 9)], at: frame)
        }
        mask.protected = [hand]
        let approval = try await project.approval(of: mask, frames: frames, for: parent, sceneID: scene.id)
        mask.approve(approval)
        try project.saveRepairMask(mask, for: parent, sceneID: scene.id)
        func freeze(_ range: Range<Int>) async throws -> TakeRecord {
            try await project.freezeRepair(
                parentID: parent.id, sceneID: scene.id, shotID: shot, operation: .region, frames: range,
                change: "Mend the cuff.", movingMask: approval
            )
        }
        await #expect(throws: StudioError.self) { try await freeze(96 ..< 108) }
        var child = try await freeze(frames)
        let draft = H3CockpitGraph.Draft(child.request.graph)
        #expect(draft.input("20", "frame_start") == .int(95))
        #expect(draft.input("20", "frame_end") == .int(106))
        #expect(draft.input("20", "mask_sha256") == .string(approval.digest))
        #expect(draft.input("11", "channel") == .string("red"))
        #expect(draft.input("71", "source") == .array([.string("10"), .int(1)]))
        try verifyMaskWorker(child)
        let input = try #require(child.inputs.first { $0.role == "mask" })
        let url = root.appendingPathComponent(input.retainedPath)
        try verifyMaskFrames(at: url, mask: mask, frames: frames)
        child.execution.state = .failed
        try project.saveTake(child, sceneID: scene.id)
        let reopened = try ProductionProject.open(at: root)
        let saved = try reopened.take(sceneID: scene.id, shotID: shot, id: child.id)
        #expect(saved.repair?.movingMask == approval)
        #expect(try saved.serverlessVariant == .fl2va)
        let plan = try await ServerlessPost(take: saved, project: reopened) { nil }
        var prepared = saved
        let payload = try prepared.prepareHubPost(plan, pins: [:])
        let assets = try #require(payload["assets"]?.objectValue)
        let packed = try #require(assets[input.digest + ".png"]?.objectValue?["data"]?.stringValue)
        #expect(try Data(base64Encoded: packed) == Data(contentsOf: url))
        let frozen = H3CockpitGraph.Draft(prepared.request.graph)
        #expect(frozen.input("20", "mask_sha256") == .string(approval.digest))
        #expect(frozen.input("11", "image") == .string(input.digest + ".png"))
        if let path = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_MASK_OUTPUT"] {
            try JSONValue.object(payload).pythonDumpsData().write(to: URL(fileURLWithPath: path))
        }
        mask.change.draw(nil, at: 100)
        try reopened.saveRepairMask(mask, for: parent, sceneID: scene.id)
        await #expect(throws: StudioError.self) { try await freeze(frames) }
        let retry = try await reopened.retryRepair(saved, sceneID: scene.id)
        #expect(retry.inputs == saved.inputs)
        #expect(retry.request.graph == child.request.graph)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(retry.request.graph) == encoder.encode(saved.request.graph))
        try Data([0]).write(to: url)
        await #expect(throws: (any Error).self) { try await reopened.retryRepair(saved, sceneID: scene.id) }
    }

    private func verifyMaskFrames(at url: URL, mask: RepairMask, frames: Range<Int>) throws {
        let image = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        try #require(CGImageSourceGetCount(image) == 12)
        for (i, frame) in frames.enumerated() {
            let picture = try #require(CGImageSourceCreateImageAtIndex(image, i, nil))
            let expected = try #require(mask.pixels(at: frame))
            let data = try #require(picture.dataProvider?.data) as Data
            let stride = picture.bitsPerPixel / 8
            let first = picture.alphaInfo == .noneSkipFirst ? 1 : 0
            let red = Data(expected.indices.map { data[($0 / 32) * picture.bytesPerRow + ($0 % 32) * stride + first] })
            #expect(red == expected)
            #expect(red.contains { $0 > 0 && $0 < 255 })
            #expect(red[6 * 32 + 9] == 0)
        }
    }

    private func verifyMaskWorker(_ child: TakeRecord) throws {
        var inventory = JSONObject()
        for (_, node) in child.request.graph.pairs {
            let kind = try #require(node.objectValue?["class_type"]?.stringValue)
            let keys = try #require(node.objectValue?["inputs"]?.objectValue?.keys)
            let fields = JSONObject(keys.filter { $0 != "mask_sha256" }.map { ($0, .array([.string("*")])) })
            inventory[kind] = .object(["input": .object(["required": .object(fields)])])
        }
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(child, info: inventory) }
    }
}
