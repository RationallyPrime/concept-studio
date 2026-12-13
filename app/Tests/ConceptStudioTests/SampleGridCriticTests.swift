import ConceptCore
@testable import ConceptStudio
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@Suite("Assistant reading of the sample grid")
struct SampleGridCriticTests {
    /// Before training, then steps 250, 500 and 750. Step 500 has no third picture.
    private func grid(in folder: URL) throws -> (SampleGrid, [String: URL]) {
        var pictures: [String: URL] = [:]
        let rows = try [0, 250, 500, 750].map { step in
            try SampleGrid.Row(
                step: step, base: step == 0, checkpoint: step == 0 ? nil : "x_\(step).safetensors", kept: false,
                cells: (0 ..< 4).map { column in
                    guard !(step == 500 && column == 2) else { return SampleGrid.Cell(prompt: column, path: nil) }
                    let path = "samples/\(step)_\(column).png"
                    let file = folder.appendingPathComponent("\(step)_\(column).png")
                    try Self.writePicture(file)
                    pictures[path] = file
                    return SampleGrid.Cell(prompt: column, path: path)
                }
            )
        }
        return (SampleGrid(runID: "x", prompts: ["a", "b", "c", "d"], seed: 42, sampleEvery: 250, rows: rows), pictures)
    }

    private static func writePicture(_ file: URL) throws {
        let context = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try #require(context.makeImage())
        let destination = try #require(
            CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func verdict(
        gain: Int?, gainCells: [String] = [], regression: Int? = nil, regressionCells: [String] = [],
        inspected: [String]
    ) -> String {
        JSONValue.object([
            "first_gain_step": gain.map(JSONValue.int) ?? .null,
            "first_gain_cells": .array(gainCells.map(JSONValue.string)),
            "first_gain_reason": .string(gain == nil ? "" : "the same face in three columns"),
            "first_regression_step": regression.map(JSONValue.int) ?? .null,
            "first_regression_cells": .array(regressionCells.map(JSONValue.string)),
            "first_regression_reason": .string(regression == nil ? "" : "the market turned into the portrait"),
            "inspected": .array(inspected.map(JSONValue.string)),
        ]).pythonDumps()
    }

    @Test
    func aFindingPointsAtCellsThatWereShownAndNamesTheEarlierRow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (grid, pictures) = try grid(in: folder)
        let client = GridReplyClient([.success(ModelReply(text: verdict(
            gain: 250, gainCells: ["R1C1", "R2C1"], regression: 750, regressionCells: ["R3C4", "R4C4"],
            inspected: ["R1C1", "R2C1", "R3C4", "R4C4"]
        ), servedModel: "test"))])

        let reading = try await SampleGridCritic(endpoint: ResolvedEndpoint(client: client))
            .read(grid, pictures: pictures)

        #expect(reading.verdict.firstGainStep == 250 && reading.verdict.firstRegressionStep == 750)
        // The cells it cites resolve to real pictures of the rows it names.
        #expect(reading.shown["R2C1"] == .init(step: 250, column: 0))
        #expect(reading.shown["R4C4"] == .init(step: 750, column: 3))
        // The picture that does not exist was not shown and is listed as not judged.
        #expect(reading.holes == ["R3C3"] && reading.shown["R3C3"] == nil)
        #expect(reading.shown.count == 15)
        #expect(reading.inspectedCount == 4)
        // The row its reasoning points to is the last one before the regression. Nothing is selected.
        #expect(reading.earlier?.step == 500)
        #expect(await client.count == 1)
    }

    @Test(arguments: [true, false])
    func anEarlierSuggestionRequiresAnInspectedPicture(missing: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (grid, pictures) = try grid(in: folder)
        let sent = pictures.filter { !missing || !$0.key.hasPrefix("samples/500_") }
        let client = GridReplyClient([.success(ModelReply(text: verdict(
            gain: 250, gainCells: ["R2C1"], regression: 750, regressionCells: ["R4C1"],
            inspected: ["R1C1", "R2C1", "R4C1"]
        ), servedModel: "test"))])
        let reading = try await SampleGridCritic(endpoint: ResolvedEndpoint(client: client))
            .read(grid, pictures: sent)
        #expect(reading.earlier?.step == 250)
    }

    @Test
    func aFindingRestingOnAMissingPictureIsSentBackAndThenRefused() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (grid, pictures) = try grid(in: folder)
        let onAHole = verdict(gain: 500, gainCells: ["R3C3"], inspected: ["R3C3"])
        let client = GridReplyClient([
            .success(ModelReply(text: onAHole, servedModel: "test")),
            .success(ModelReply(text: onAHole, servedModel: "test")),
        ])
        await #expect(throws: (any Error).self) {
            _ = try await SampleGridCritic(endpoint: ResolvedEndpoint(client: client)).read(grid, pictures: pictures)
        }
        // It was told why once and asked again; the second identical answer is not accepted.
        #expect(await client.count == 2)
    }

    @Test
    func whatAVerdictMayRestOn() throws {
        let shown: [String: SampleGridCritic.Shown] = [
            "R1C1": .init(step: 0, column: 0), "R2C1": .init(step: 250, column: 0),
            "R3C1": .init(step: 500, column: 0), "R1C2": .init(step: 0, column: 1),
        ]
        func problems(_ text: String) throws -> [String] {
            let verdict = try JSONDecoder().decode(SampleGridVerdict.self, from: Data(text.utf8))
            return SampleGridCritic.problems(verdict, shown: shown, holes: ["R2C2"])
        }
        #expect(try problems(verdict(gain: nil, inspected: ["R1C1", "R2C1"])).isEmpty)
        #expect(try problems(verdict(gain: 250, gainCells: ["R1C1", "R2C1"], inspected: ["R1C1", "R2C1"])).isEmpty)
        // Each of these rests on something that was not there.
        let refused = try [
            verdict(gain: nil, inspected: []),
            verdict(gain: nil, inspected: ["R1C1", "R1C1"]),
            verdict(gain: nil, inspected: ["R1C2", "R2C1"]),
            verdict(gain: 250, gainCells: ["R2C2"], inspected: ["R2C2"]), // a missing picture
            verdict(gain: 250, gainCells: ["R9C9"], inspected: ["R9C9"]), // a cell that was never shown
            verdict(gain: 250, gainCells: ["R1C1"], inspected: ["R1C1"]), // no cell from the row it names
            verdict(gain: 0, gainCells: ["R1C1"], inspected: ["R1C1"]), // the untrained row is not a gain
            verdict(gain: 250, gainCells: ["R2C1"], inspected: []), // cited but not inspected
            verdict(gain: nil, regression: 500, regressionCells: ["R3C1"], inspected: ["R3C1"]), // no gain first
            verdict(
                gain: 500, gainCells: ["R3C1"], regression: 250, regressionCells: ["R2C1"],
                inspected: ["R2C1", "R3C1"]
            ), // a regression before the gain
        ].map(problems)
        #expect(refused.allSatisfy { !$0.isEmpty })
    }

    @Test
    func noReadingWithoutTheUntrainedRowAndACheckpointRow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (grid, pictures) = try grid(in: folder)
        let client = GridReplyClient([])
        let critic = SampleGridCritic(endpoint: ResolvedEndpoint(client: client))
        // Only the untrained row's pictures reached the Mac.
        let onlyBase = pictures.filter { $0.key.hasPrefix("samples/0_") }
        await #expect(throws: StudioError.self) { _ = try await critic.read(grid, pictures: onlyBase) }
        // The untrained row's pictures are missing.
        let noBase = pictures.filter { !$0.key.hasPrefix("samples/0_") }
        await #expect(throws: StudioError.self) { _ = try await critic.read(grid, pictures: noBase) }
        let disjoint = pictures.filter { $0.key == "samples/0_0.png" || $0.key == "samples/250_1.png" }
        await #expect(throws: StudioError.self) { _ = try await critic.read(grid, pictures: disjoint) }
        #expect(await client.count == 0)
    }
}

private actor GridReplyClient: ModelClient {
    nonisolated let requestedModel = "grid-test"
    let replies: [Result<ModelReply, ModelError>]
    var count = 0

    init(_ replies: [Result<ModelReply, ModelError>]) {
        self.replies = replies
    }

    func request(
        instructions _: String, messages _: [ChatMessage], output _: OutputRequest, settings _: RequestSettings,
        onPartialText _: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        count += 1
        return try #require(replies.dropFirst(count - 1).first, "Unexpected model request \(count)").get()
    }
}
