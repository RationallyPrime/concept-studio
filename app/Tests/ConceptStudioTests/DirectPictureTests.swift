import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

private struct PictureFixture: HTTPStreamingTransport {
    let run: @Sendable (URLRequest) throws -> HTTPResponse

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try run(request)
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let reply = try run(request)
        return HTTPStreamResponse(status: reply.status, headers: reply.headers, body: AsyncThrowingStream { stream in
            stream.yield(Data(reply.body.prefix(13)))
            stream.yield(Data(reply.body.dropFirst(13)))
            stream.finish()
        })
    }
}

@Suite("Direct pictures", .serialized)
struct DirectPictureTests {
    private let keys = StaticKeyStore([
        .openai: "open-key", .google: "google-key", .xai: "grok-key", .meta: "muse-key",
    ])
    private func tile(_ width: Int = 64) throws -> Data {
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.25, green: 0.57, blue: 0.99, alpha: 1)
        ctx.fill(CGRect(x: 2, y: 2, width: width - 4, height: 60))
        return try MediaEditor.png(#require(ctx.makeImage()))
    }

    private func sample() async throws -> GeneratedPicture {
        let image = try tile()
        let client = ImageModelClient(keys: keys, transport: PictureFixture { _ in
            try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: [
                "data": [["b64_json": image.base64EncodedString()]],
            ]))
        })
        var recipe = PictureRecipe(model: .sunburst)
        recipe.prompt = "Studio profile"
        return try await client.generate(recipe)
    }

    @Test func keySelectionAndPreflight() async throws {
        let transport = PictureFixture { _ in
            Issue.record("Invalid input reached the network")
            throw URLError(.badURL)
        }
        let client = ImageModelClient(keys: keys, transport: transport)
        #expect(try client.availableModels() == PictureModel.allCases)
        #expect(try ImageModelClient(keys: StaticKeyStore([.google: "k"])).availableModels() == [.banana])
        #expect(try ImageModelClient(keys: StaticKeyStore([.xai: "k"])).availableModels() == [.imagine])
        #expect(try ImageModelClient(keys: StaticKeyStore([.meta: "k"])).availableModels() == [.muse])
        #expect(try ImageModelClient(keys: StaticKeyStore([.openai: "k"])).availableModels() == [.sunburst, .flare])
        #expect(try ImageModelClient(keys: StaticKeyStore([.openai: " "])).availableModels().isEmpty)
        var recipe = PictureRecipe(model: .banana)
        await #expect(throws: ConfigurationError.self) { try await client.generate(recipe) }
        recipe.prompt = "A test"
        let input = try PictureInput(name: "stamp", png: tile())
        await #expect(throws: ConfigurationError.self) { try await client.generate(
            recipe,
            inputs: Array(repeating: input, count: 15)
        ) }
        recipe.transparent = true
        await #expect(throws: ConfigurationError.self) { try await client.generate(recipe) }
        recipe.model = .flare
        await #expect(throws: ConfigurationError.self) { try await client.generate(
            recipe,
            inputs: [input],
            markup: tile(31)
        ) }
        await #expect(throws: ConfigurationError.self) { try await client.generate(recipe, markup: input.png) }
        recipe.quality = .low
        #expect(abs(recipe.outputUSD - 0.02472) < 0.000001)
    }

    @Test func openAIEditStreamsOnlyFinishedResultAndKeepsInputOrder() async throws {
        let first = try tile(), second = try tile(22)
        let picture = try tile(33)
        let transport = PictureFixture { request in
            #expect(request.url?.absoluteString == "https://api.openai.com/v1/images/edits")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer open-key")
            let body = try #require(request.httpBody)
            let base = try #require(body.range(of: first))
            let extra = try #require(body.range(of: second))
            #expect(base.upperBound < extra.lowerBound)
            #expect(body.range(of: Data("name=\"markup\"".utf8)) != nil)
            #expect(body.range(of: Data("name=\"stream\"".utf8)) != nil)
            let b64 = picture.base64EncodedString()
            let events = """
            data: {"type":"image_edit.partial_image","b64_json":"\(second.base64EncodedString())"}

            data: {"type":"image_edit.completed","b64_json":"\(b64)","usage":{"output_tokens":824}}

            """
            return HTTPResponse(
                status: 200,
                headers: ["content-type": "text/event-stream", "x-request-id": "abc"],
                body: Data(events.utf8)
            )
        }
        var recipe = PictureRecipe(model: .flare)
        recipe.prompt = "Make the handle red"
        let inputs = [PictureInput(name: "base", png: first), PictureInput(name: "ref", png: second)]
        let result = try await ImageModelClient(keys: keys, transport: transport)
            .generate(recipe, inputs: inputs, markup: first) { partial in #expect(partial == second) }
        #expect(result.png == picture)
        #expect(result.receipt.inputs.map(\.name) == ["base", "ref"])
        #expect(result.receipt.requestID == "abc")
        #expect(result.receipt.width == 33)
        #expect(result.receipt.estimatedUSD == 0.02472)
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
        let data = try #require(request.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func grokEditSendsItsSettingsAndKeepsAJPEGAnswerAsPNGAtTheChargedPrice() async throws {
        let first = try tile(), second = try tile(22)
        let jpeg = try Images.providerImage(tile(33), suffix: ".jpg").data
        let transport = PictureFixture { request in
            #expect(request.url?.absoluteString == "https://api.grok.com/v1/images/edits")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer grok-key")
            let body = try Self.body(request)
            #expect(body["model"] as? String == "grok-imagine-image-2.0")
            #expect(body["aspect_ratio"] as? String == "16:9")
            #expect(body["resolution"] as? String == "2k")
            #expect(body["quality"] as? String == "medium")
            #expect(body["image"] == nil)
            let pictures = try #require(body["images"] as? [[String: String]])
            #expect(pictures.map { $0["url"] } == [first, second].map {
                "data:image/png;base64," + $0.base64EncodedString()
            })
            return try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: [
                "data": [["b64_json": jpeg.base64EncodedString(), "mime_type": "image/jpeg"]],
                "usage": ["cost_in_usd_ticks": 1_000_000_000],
            ]))
        }
        var recipe = PictureRecipe(model: .sunburst)
        recipe.quality = .max
        recipe.model = .imagine
        recipe.fitModel()
        recipe.shape = .wide
        recipe.prompt = "The coat from <IMAGE_1> on <IMAGE_0>"
        // Two cents over the 2K price for medium, and a cent for each picture sent.
        #expect(abs(recipe.usd(sending: 2) - 0.10) < 0.000001)
        let inputs = [PictureInput(name: "base", png: first), PictureInput(name: "coat", png: second)]
        let result = try await ImageModelClient(keys: keys, transport: transport).generate(recipe, inputs: inputs)
        #expect(result.png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        #expect(result.receipt.width == 33)
        #expect(result.receipt.estimatedUSD == 0.1)
    }

    @Test func museAsksForTheFrameInPixelsAndPaysForOnePicture() async throws {
        let png = try tile()
        let transport = PictureFixture { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer muse-key")
            let body = try Self.body(request)
            #expect(body["size"] as? String == "2048x1152")
            #expect(body["output_format"] as? String == "png")
            let editing = body["images"] != nil
            #expect(request.url?.absoluteString
                == "https://api.meta.ai/v1/images/" + (editing ? "edits" : "generations"))
            if editing {
                let pictures = try #require(body["images"] as? [[String: String]])
                #expect(pictures == [["image_url": "data:image/png;base64," + png.base64EncodedString()]])
            }
            // Meta counts tokens for reference but charges by the picture.
            return try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: [
                "data": [["b64_json": png.base64EncodedString()]], "usage": ["output_tokens": 90000],
            ]))
        }
        let client = ImageModelClient(keys: keys, transport: transport)
        var recipe = PictureRecipe(model: .muse)
        recipe.shape = .wide
        recipe.prompt = "A pier at dusk"
        for inputs in [[], [PictureInput(name: "pier", png: png)]] {
            let result = try await client.generate(recipe, inputs: inputs)
            #expect(result.receipt.estimatedUSD == 0.01)
        }
    }

    @Test func partialAndTruncatedRepliesAreNeverKept() async throws {
        let png = try tile()
        let b64 = png.base64EncodedString()
        let message = "data: {\"type\":\"image_generation.partial_image\",\"b64_json\":\"\(b64)\"}\n\n"
        var recipe = PictureRecipe(model: .sunburst)
        recipe.prompt = "Mug"
        let partial = ImageModelClient(keys: keys, transport: PictureFixture { _ in
            HTTPResponse(status: 200, headers: ["content-type": "text/event-stream"], body: Data(message.utf8))
        })
        await #expect(throws: ModelError.self) { try await partial.generate(recipe) { _ in }}
        let broken = ImageModelClient(keys: keys, transport: PictureFixture { _ in
            HTTPResponse(status: 200, body: Data("{\"data\":[{\"b64_json\":\"YWJj\"}]}".utf8))
        })
        await #expect(throws: ConfigurationError.self) { try await broken.generate(recipe) }
    }

    @MainActor @Test func pictureSheetsCoverTheDarkWindowBehindTheirLightControls() throws {
        let source = try PictureSource(png: tile(), name: "Base")
        let session = makeTestSession()
        let sheet = PictureSheet(
            session: session,
            purpose: .asset(.style),
            destination: "Study",
            inputs: [source]
        ) { _ in }
        let markup = PictureMarkup(source: source, markup: .constant(nil))

        func check(_ content: some View) throws {
            // Cast & World provides light controls even when the native sheet behind them is dark.
            let host = NSHostingView(rootView: content.environment(\.colorScheme, .light).background(Color.black))
            let bounds = NSRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.contentView = nil; window.close() }
            host.layoutSubtreeIfNeeded()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let margin = try #require(bitmap.colorAt(x: 6, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceGray))
            #expect(margin.whiteComponent > 0.9)
        }
        try check(sheet)
        try check(markup)
    }

    @MainActor @Test func keepThreeViewsWithoutARental() async throws {
        let root = temporaryTestDirectory()
        let prefs = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults, secrets: MemorySecretStore(["google": "test-key"]))
        var project = try ProductionProject.create(at: root)
        let asset = project.newAsset(name: "Lexie", role: .character)
        try project.storeAsset(asset)
        let original = root.appendingPathComponent("original.png")
        let png = try tile()
        try png.write(to: original)
        try project.addPictures([original], cuts: [:], to: asset.id)
        session.production = project
        let wire = PictureFixture { request in
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "test-key")
            #expect(request.value(forHTTPHeaderField: "Api-Revision") == "2026-05-20")
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["store"] as? Bool == false)
            let input = try #require(body["input"] as? [[String: String]])
            #expect(input.map { $0["type"] } == ["text", "image"])
            let bytes = try JSONSerialization.data(withJSONObject: ["id": "test", "steps": [
                ["type": "user_input", "content": [["type": "image", "data": "wrong"]]],
                ["type": "model_output", "content": [["type": "image", "data": png.base64EncodedString()]]],
            ]])
            return HTTPResponse(status: 200, body: bytes)
        }
        let view = PictureSheet(
            session: session,
            purpose: .asset(.character),
            destination: "Lexie",
            inputs: [PictureSource(file: original)],
            transport: wire
        ) { result in
            try session.production?.keepPicture(result, for: asset.id)
        }
        let controls = ShotControls(content: view)
        defer { controls.close() }
        // Inserting text and finishing a request both leave the button present but disabled
        // until SwiftUI commits the change. Synchronize on the actionable control at each step.
        func pressWhenReady(_ title: String, at location: SourceLocation = #_sourceLocation) async throws {
            try await waitUntil({
                controls.find(title, control: true)?.isAccessibilityEnabled?() == true
            }, sourceLocation: location)
            try await controls.press(title)
        }
        try await controls.write("Full length", in: "Picture direction")
        try await pressWhenReady("Generate with Google")
        try await pressWhenReady("Discard")
        try await waitUntil { controls.containsText("Generate with Google") }
        #expect(try ProductionProject.open(at: root).assets.first?.pictures.count == 1)
        for count in 1 ... 3 {
            try await pressWhenReady(count == 1 ? "Generate with Google" : "Generate again with Google")
            #expect(session.production?.assets.first?.pictures.count == count)
            try await pressWhenReady("Keep in Lexie")
            try await waitUntil { session.production?.assets.first?.pictures.count == count + 1 }
        }
        let reopened = try ProductionProject.open(at: root)
        let kept = try #require(reopened.assets.first)
        let files = kept.currentPictureBuildInputs(in: root)
        try #require(files.count == 4)
        #expect(Set(files.map(\.fileURL)).count == 4)
        #expect(try Data(contentsOf: files[0].fileURL) == png)
        #expect(PictureReceipt.read(files[0].fileURL) == nil)
        for file in files.dropFirst() {
            #expect(PictureReceipt.read(file.fileURL)?.recipe.model == .banana)
        }
        #expect(session.compute.jobs.records.isEmpty)
    }

    @MainActor @Test func keepAnalyzesTheNewTrainingPictureWithoutReopening() async throws {
        let root = temporaryTestDirectory()
        let prefs = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults)
        session.project = try StudioProject.create(at: root)
        let picture = try await sample()
        try session.keepTrainingPicture(picture, in: root)
        let id = try #require(session.selectedImageID)
        let analysis = try #require(session.analysisTask)
        await analysis.value
        #expect(session.analyses[id] != nil)
    }

    @MainActor @Test func drawnMarkupFitsTheBaseAndPlateCanBeUndone() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try await sample()
        let source = try MediaEditor.orientedImage(result.png)
        let layer = try PictureMarkup.render(
            [[CGPoint(x: 0.2, y: 0.7), CGPoint(x: 0.7, y: 0.8)]], image: source
        )
        let overlay = try MediaEditor.orientedImage(layer)
        #expect(overlay.width == source.width && overlay.height == source.height)
        #expect(layer != result.png)
        let store = try ShotsStore(
            catalog: ContentCatalog.bundled(), document: ShotsSamples.twoPersonWalk(), saveURL: nil
        )
        let previous = store.currentShot?.plateID
        let id = try result.withFile { file in
            try store.addPlate(from: file, projectDirectory: root, receipt: result.receipt)
        }
        #expect(store.currentShot?.plateID == id)
        let plate = try #require(store.currentPlate)
        let saved = try PlateImages.url(of: plate, in: PlateImages.folder(inProject: root))
        #expect(try Data(contentsOf: saved) == result.png)
        #expect(PictureReceipt.read(saved)?.recipe == result.receipt.recipe)
        store.undo()
        #expect(store.currentShot?.plateID == previous)
    }

    @Test func receiptTravelsWithCropCopyFrameAndTrainingExclusion() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("project")
        let result = try await sample()
        var project = try ProductionProject.create(at: folder)
        let asset = project.newAsset(name: "Stand", role: .item)
        try project.storeAsset(asset)
        try project.keepPicture(result, for: asset.id)
        let picture = try #require(project.assets.first?.pictures.first)
        let file = try picture.source(in: folder)
        try project.cropPicture(picture.id, to: CGRect(x: 0, y: 0, width: 0.5, height: 1), in: asset.id)
        let copyURL = root.appendingPathComponent("copy")
        var copy = try ProductionProject.create(at: copyURL)
        let copied = try copy.copyAsset(#require(project.assets.first), from: folder, build: nil)
        let url = try #require(copied.pictures.first).source(in: copyURL)
        #expect(PictureReceipt.read(url)?.recipe == result.receipt.recipe)
        let frame = try copy.importFramePicture(url)
        guard case let .picture(path) = frame else { Issue.record("Missing frame"); return }
        #expect(PictureReceipt.read(copyURL.appendingPathComponent(path))?.recipe == result.receipt.recipe)
        var training = try StudioProject.create(at: root.appendingPathComponent("training"))
        let id = try training.keepTrainingPicture(result)
        let crop = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        try training.approveTarget(
            id: id, data: MediaEditor.cropped(result.png, rectangle: crop), name: id,
            selection: MediaSelection(originalName: id, crop: crop)
        )
        let target = training.imagesDirectory.appendingPathComponent(id)
        #expect(PictureReceipt.read(target)?.recipe == result.receipt.recipe)
        try training.undoCuration()
        #expect(try Data(contentsOf: target) == result.png)
        try training.setIncluded(id, false)
        #expect(try PictureReceipt.read(#require(training.excludedImages.first).url)?.recipe == result.receipt.recipe)
    }
}
