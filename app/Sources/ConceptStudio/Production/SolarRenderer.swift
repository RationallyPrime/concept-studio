import ConceptCore
import Foundation
import PrevisCore

struct SolarShot: Codable {
    let canvas: ShotCanvas
    let mode: SolarMode
}

enum SolarMode: String, Codable, CaseIterable {
    case economy, faster

    var title: String {
        self == .economy ? "Full scene · RTX 5090" : "Full scene · RTX PRO 6000"
    }

    static var invalid: StudioError {
        .message("Check the Full scene duration, canvas, blocking and opening picture before rendering.")
    }

    static func supports(_ canvas: ShotCanvas, frames: Int) -> Bool {
        guard (22 ... 158).contains(frames), FrameGrid.isValid(frames) else { return false }
        return canvases.contains { $0 == canvas || $0 == ShotCanvas(width: canvas.height, height: canvas.width) }
    }

    private static let canvases = [
        ShotCanvas(width: 896, height: 512), ShotCanvas(width: 1120, height: 640), ShotCanvas(width: 1344, height: 768),
    ]

    /// The closest size this worker renders, for a shot that is already about 16:9 or 9:16.
    static func closest(to canvas: ShotCanvas) -> ShotCanvas? {
        let long = Double(max(canvas.width, canvas.height)), short = Double(min(canvas.width, canvas.height))
        guard short > 0, (1.6 ... 1.9).contains(long / short),
              let size = canvases.min(by: { abs(Double($0.width) - long) < abs(Double($1.width) - long) }) else {
            return nil
        }
        return canvas.width > canvas.height ? size : ShotCanvas(width: size.height, height: size.width)
    }

    func validate(_ input: JSONObject) throws {
        guard let spec = input["graph"]?.objectValue, let files = input["assets"]?.objectValue,
              let frames = spec["frames"]?.intValue,
              let width = spec["width"]?.intValue, let height = spec["height"]?.intValue,
              Self.supports(ShotCanvas(width: width, height: height), frames: frames),
              let seed = spec["seed"]?.intValue, seed >= 0,
              ["summary", "description"].allSatisfy({ key in
                  guard let value = spec[key]?.stringValue else { return false }
                  return (1 ... 12000)
                      .contains(value.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.count)
              }),
              files["structure.mp4"] != nil, files.pairs.allSatisfy({ name, item in
                  guard ["structure.mp4", "first.png"].contains(name), let row = item.objectValue,
                        let size = row["bytes"]?.intValue, (1 ... 268_435_456).contains(size),
                        row["sha256"]?.stringValue?.wholeMatch(of: /[a-f0-9]{64}/) != nil else { return false }
                  return (row["data"] == nil) != (row["url"] == nil)
              }) else { throw Self.invalid }
    }
}

extension SolarMode {
    var measuredSpeed: String {
        switch self {
        case .economy:
            "158 frames at 1344 × 768 took 170 seconds warm. The first run took 200 plus 282 in queue."
        case .faster:
            "158 frames at 1344 × 768 took 124–131 seconds warm. Startup can add several minutes."
        }
    }
}

extension ServerlessRenderRoute {
    var solarMode: SolarMode? {
        if case let .solar(mode) = self { return mode }
        return nil
    }
}

extension ShotPlan {
    var solarMode: SolarMode {
        serverlessQuality == .maximum ? .faster : .economy
    }

    var usesSolar: Bool {
        fullScene == true && branches.contains(.controlVideo)
    }

    func requireSolarBlocking(_ shot: Shot, in scene: PrevisScene) throws {
        guard shot.model == .h3, usesSolar else { return }
        guard shot.hasBlocking(in: scene) else { throw StudioError.message("Stage the shot in Blockout first.") }
        if let problem = solarIssue(for: shot) { throw StudioError.message(problem) }
    }

    func solarIssue(for shot: Shot) -> String? {
        guard shot.frameCount <= 158 else {
            return "Full scene currently supports up to 158 frames. Use Pose or Layout boxes for longer shots."
        }
        guard shot.model == .h3, restyle == nil, timedGuide == nil, source(for: .last) == .none else {
            return "Full scene needs H3 with no last frame, Restyle or timed guide."
        }
        guard routes.allSatisfy({ $0.method == .textOnly }) else {
            return "Use the cast to make a first picture, then choose Text only for each asset in Full scene."
        }
        guard SolarMode.supports(shot.canvas, frames: shot.frameCount) else {
            return "Choose 896 × 512, 1120 × 640 or 1344 × 768 in either orientation and at least 22 frames."
        }
        return nil
    }

    func solarRequest(_ shot: Shot, seed: Int, text: String) throws -> TakeRequest {
        if let problem = solarIssue(for: shot) { throw StudioError.message(problem) }
        var request = TakeRequest(
            recipeID: recipe(for: shot),
            seed: seed,
            expectedFrameCount: shot.frameCount,
            graph: [:]
        )
        request.solar = SolarShot(canvas: shot.canvas, mode: solarMode)
        request.reviewedPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        request.branches = [.manualPrompts, .controlVideo]
        if source(for: .first) != .none { request.branches.insert(.startFrame) }
        request.routes = routes
        request.requestedSeconds = duration(for: shot)
        return request
    }
}

extension TakeRecord {
    mutating func solarPayload(directory: URL, transfers: [String: RenderHubFile]) throws -> JSONObject {
        guard let solar = request.solar, execution.retainLatent != true else { throw SolarMode.invalid }
        let canvas = solar.canvas
        let text = request.reviewedPrompt
        let spec: JSONObject = [
            "width": .int(canvas.width), "height": .int(canvas.height),
            "frames": .int(request.expectedFrameCount), "seed": .int(request.seed),
            "summary": .string(String(text.prefix(while: { !$0.isNewline }).prefix(600))),
            "description": .string(text),
        ]
        var assets = JSONObject()
        for index in inputs.indices where inputs[index].socket != nil {
            let input = inputs[index]
            let name: String
            switch input.role {
            case H3CockpitGraph.Branch.controlVideo.rawValue: name = "structure.mp4"
            case H3CockpitGraph.Branch.startFrame.rawValue: name = "first.png"
            default: throw SolarMode.invalid
            }
            guard assets[name] == nil else { throw SolarMode.invalid }
            if let pin = transfers[input.digest] {
                guard pin.sha256 == input.digest else { throw SolarMode.invalid }
                assets[name] = pin.value
            } else {
                guard let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: directory),
                      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                      size <= RunPodServerless.maxRequestBytes * 3 / 4,
                      try RunArtifacts.sha256(of: url) == input.digest else { throw SolarMode.invalid }
                assets[name] = try .object([
                    "sha256": .string(input.digest), "bytes": .int(size),
                    "data": .string(Data(contentsOf: url).base64EncodedString()),
                ])
            }
            inputs[index].stagedName = name
        }
        guard request.branches.contains(.startFrame) == (assets["first.png"] != nil) else { throw SolarMode.invalid }
        let payload: JSONObject = ["graph": .object(spec), "assets": .object(assets)]
        try solar.mode.validate(payload)
        execution.hubFiles = transfers
        return payload
    }
}
