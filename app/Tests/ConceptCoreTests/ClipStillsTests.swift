@testable import ConceptCore
import Foundation
import Testing

private actor ClipStillsWire: HTTPTransport {
    private(set) var requests: [URLRequest] = []

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        return HTTPResponse(status: 400, body: Data("{}".utf8))
    }
}

@Suite("clips for models that take no video")
struct ClipStillsTests {
    private let clip = Data("synthetic-clip-bytes".utf8)
    private let still = Data("synthetic-frame-sheet".utf8)

    /// The key goes to its own lab, which is sent the frames and none of the video.
    @Test(arguments: [
        ("anthropic:claude-sonnet-5-6", "api.anthropic.com"),
        ("openai:gpt-6.2-sol", "api.openai.com"),
        ("xai:grok-4.7", "api.grok.com"),
        ("vercel:anthropic/claude-sonnet-5.6", "ai-gateway.vercel.sh"),
        ("openrouter:anthropic/claude-sonnet-5.6", "openrouter.ai"),
    ])
    func aClipGoesAsStillFrames(spec: String, host: String) async throws {
        let wire = ClipStillsWire()
        let still = still
        let endpoint = try Endpoints.resolve(
            spec, keys: StaticKeyStore([.anthropic: "k", .openai: "k", .xai: "k", .vercel: "k", .openrouter: "k"]),
            transport: wire, clipStills: { _, _ in [.image(data: still, mediaType: "image/jpeg")] }
        )
        await #expect(throws: (any Error).self) {
            try await endpoint.client.request(
                instructions: "Caption it.", messages: [.user([.video(data: clip, mediaType: "video/mp4")])],
                output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
                settings: endpoint.settings
            )
        }
        let request = try #require(await wire.requests.first)
        #expect(request.url?.host() == host)
        let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
            .replacingOccurrences(of: "\\/", with: "/")
        #expect(body.contains(still.base64EncodedString()))
        #expect(!body.contains(clip.base64EncodedString()))
    }

    @Test(arguments: ["anthropic:claude-sonnet-5-6", "openai:gpt-6.2-sol", "openrouter:anthropic/claude-sonnet-5.6"])
    func framesTooLargeToSendAreRefusedOnTheMac(spec: String) async throws {
        let wire = ClipStillsWire()
        let large = Data(count: MediaInput.maximumVideoRequestBytes)
        let endpoint = try Endpoints.resolve(
            spec, keys: StaticKeyStore([.anthropic: "k", .openai: "k", .openrouter: "k"]),
            transport: wire, clipStills: { _, _ in [.image(data: large, mediaType: "image/jpeg")] }
        )
        await #expect(throws: ConfigurationError.self) {
            try await endpoint.client.request(
                instructions: "Caption it.", messages: [.user([.video(data: clip, mediaType: "video/mp4")])],
                output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
                settings: endpoint.settings
            )
        }
        #expect(await wire.requests.isEmpty)
    }

    @Test func aModelThatWatchesClipsGetsTheClip() async throws {
        let wire = ClipStillsWire()
        let endpoint = try Endpoints.resolve(
            "meta:muse-spark-1.3", keys: StaticKeyStore([.meta: "k"]), transport: wire,
            clipStills: { _, _ in
                Issue.record("A model that takes video was sent stills")
                return []
            }
        )
        await #expect(throws: (any Error).self) {
            try await endpoint.client.request(
                instructions: "Caption it.", messages: [.user([.video(data: clip, mediaType: "video/mp4")])],
                output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
                settings: endpoint.settings
            )
        }
        let request = try #require(await wire.requests.first)
        #expect(request.url?.host() == "api.meta.ai")
        let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(body.replacingOccurrences(of: "\\/", with: "/").contains(clip.base64EncodedString()))
    }
}
