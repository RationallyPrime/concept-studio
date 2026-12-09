@testable import ConceptStudio
import Foundation
import Testing

@Suite("Cockpit WebSocket previews")
struct H3CockpitLiveFeedTests {
    @MainActor
    @Test func socketKeepsProxyPathAndClientID() throws {
        let id = UUID()
        let https = try #require(URL(string: "https://comfy.example/proxy"))
        #expect(H3CockpitLiveFeed.socketURL(server: https, clientID: id)?.absoluteString
            == "wss://comfy.example/proxy/ws?clientId=\(id.uuidString)")
        let local = try #require(URL(string: "http://127.0.0.1:8188"))
        #expect(H3CockpitLiveFeed.socketURL(server: local, clientID: id)?.scheme == "ws")
        let unsafe = try #require(URL(string: "http://comfy.example"))
        #expect(H3CockpitLiveFeed.socketURL(server: unsafe, clientID: id) == nil)
    }

    @Test func readsProgressAndKJMediaForTheExecutingTake() {
        var events = H3CockpitLiveEvents(promptID: "take-one")
        let movie = #"""
        {"type":"kj_preview_override","data":{"node_id":"190","step":2,"total":8,"image":"YQ==","mime":"video/mp4"}}
        """#
        #expect(events.read(.string(movie)) == nil)
        #expect(events.read(.string(#"{"type":"execution_start","data":{"prompt_id":"other"}}"#)) == nil)
        #expect(events.read(.string(movie)) == nil)
        let own = #"{"type":"progress","data":{"prompt_id":"take-one","node":"71","value":2,"max":8}}"#
        #expect(events.read(.string(own))?.progress == "Generating · 2 of 8")
        #expect(events.read(.string(movie))?.frame == .mp4(Data("a".utf8)))
        let image = #"""
        {"type":"kj_preview_override","data":{"node_id":"191","step":3,"total":6,"image":"Yg==","mime":"image/webp"}}
        """#
        #expect(events.read(.string(image)) == .init(
            progress: "Enhancing · 3 of 6",
            fraction: 0.5,
            frame: .webp(Data("b".utf8))
        ))
        let first = #"{"type":"kj_preview_override","data":{"node_id":"191","step":0,"total":6,"image":"Yw=="}}"#
        #expect(events.read(.string(first))?.frame == .still(Data("c".utf8)))
        _ = events.read(.string(#"{"type":"execution_success","data":{"prompt_id":"take-one"}}"#))
        #expect(events.read(.string(movie)) == nil)
    }

    @Test func scopesTaggedAndLegacyBinaryImages() {
        var events = H3CockpitLiveEvents(promptID: "take-one")
        let image = Data([10, 11, 12])
        func tagged(_ id: String) -> URLSessionWebSocketTask.Message {
            let metadata = Data(#"{"prompt_id":"\#(id)","image_type":"image/png"}"#.utf8)
            let size = UInt32(metadata.count).bigEndian
            let length = withUnsafeBytes(of: size) { Data($0) }
            return .data(Data([0, 0, 0, 4]) + length + metadata + image)
        }
        let legacy = URLSessionWebSocketTask.Message.data(Data([0, 0, 0, 1, 0, 0, 0, 2]) + image)
        #expect(events.read(tagged("other")) == nil)
        #expect(events.read(tagged("take-one"))?.frame == .still(image))
        #expect(events.read(legacy) == nil)
        let reconnect = #"{"type":"executing","data":{"node":"71"}}"#
        #expect(events.read(.string(reconnect))?.progress == "Generating…")
        #expect(events.read(legacy)?.frame == .still(image))
        #expect(events.read(.data(Data([0, 0, 0, 4, 255, 255, 255, 255, 10]))) == nil)
    }
}
