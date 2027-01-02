import Foundation

extension ImageModelClient {
    struct Reply: Sendable {
        let png: Data
        let id: String?
        let model: String?
        let usage: [String: Int]
        func cost(for recipe: PictureRecipe) -> Double? {
            switch recipe.model {
            case .banana:
                let inputs = Double(usage["total_input_tokens"] ?? 0)
                let thinking = Double(usage["total_thought_tokens"] ?? 0)
                return recipe.outputUSD + (inputs * 1.5 + thinking * 7.5) / 1_000_000
            // xAI says what it charged. A US dollar is ten billion ticks.
            case .imagine: return usage["cost_in_usd_ticks"].map { Double($0) / 10_000_000_000 }
            // One price for each picture returned, whatever the reply counts.
            case .muse: return recipe.outputUSD
            case .sunburst, .flare:
                guard let output = usage["output_tokens_details.image_tokens"] ?? usage["output_tokens"] else {
                    return nil
                }
                let text = Double(usage["input_tokens_details.text_tokens"] ?? 0)
                let image = Double(usage["input_tokens_details.image_tokens"] ?? 0)
                return (text * 5 + image * 8 + Double(output) * 30) / 1_000_000
            }
        }
    }

    func receive(_ request: URLRequest, preview: Preview?) async throws -> Reply {
        if let preview, let streaming = transport as? any HTTPStreamingTransport {
            let response = try await streaming.stream(request)
            defer { response.cancel() }
            if !(200 ..< 300).contains(response.status) {
                let body = try await response.collect(limit: 2048)
                throw ModelError.http(status: response.status, body: String(data: body, encoding: .utf8) ?? "")
            }
            if response.headers["content-type"]?.contains("text/event-stream") == true {
                for try await event in response.events {
                    try Task.checkCancellation()
                    if event.data == "[DONE]" { break }
                    let object = try Self.object(Data(event.data.utf8))
                    let type = object["type"] as? String ?? event.event ?? ""
                    if type.hasSuffix(".partial_image"), let b64 = object["b64_json"] as? String,
                       let data = Data(base64Encoded: b64) { await preview(data) }
                    if type.hasSuffix(".completed") {
                        return try Self.decode(object, headers: response.headers)
                    }
                }
                throw ModelError
                    .malformedReply("Stream ended before the finished picture. Check usage before retrying.")
            }
            let body = try await response.collect(limit: 128 * 1024 * 1024)
            return try Self.decode(Self.object(body), headers: response.headers)
        }
        let response = try await transport.send(request)
        guard (200 ..< 300).contains(response.status) else {
            throw ModelError.http(
                status: response.status,
                body: String(data: response.body.prefix(2048), encoding: .utf8) ?? ""
            )
        }
        return try Self.decode(Self.object(response.body), headers: response.headers)
    }

    private typealias Object = [String: Any]
    private static func object(_ data: Data) throws -> Object {
        guard let parsed = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw ModelError.malformedReply("Expected an image response.")
        }
        if parsed["error"] != nil || parsed["type"] as? String == "error" {
            throw ModelError.malformedReply(ModelError.providerMessage(in: String(
                data: data.prefix(2048), encoding: .utf8
            ) ?? "Image request failed."))
        }
        return parsed
    }

    private static func decode(_ object: Object, headers: [String: String]) throws -> Reply {
        var encoded = object["b64_json"] as? String
        if let images = object["data"] as? [Object] { encoded = images.first?["b64_json"] as? String }
        if let steps = object["steps"] as? [Object] {
            for step in steps where step["type"] as? String == "model_output" {
                let blocks = step["content"] as? [Object] ?? []
                for block in blocks where block["type"] as? String == "image" {
                    encoded = block["data"] as? String
                }
            }
        }
        guard let encoded, let bytes = Data(base64Encoded: encoded) else {
            throw ModelError.malformedReply("No final image was returned. Check the prompt and provider usage.")
        }
        var usage = [String: Int]()
        for (key, value) in object["usage"] as? Object ?? [:] {
            if let count = value as? Int { usage[key] = count }
            if let detail = value as? [String: Int] {
                for (kind, count) in detail {
                    usage[key + "." + kind] = count
                }
            }
        }
        let id = headers["x-request-id"] ?? headers["x-goog-request-id"] ?? object["id"] as? String
        return try Reply(png: asPNG(bytes), id: id, model: object["model"] as? String, usage: usage)
    }

    /// Every picture Studio keeps is a PNG. xAI answers with a JPEG unless its quality setting produces a PNG.
    private static func asPNG(_ data: Data) throws -> Data {
        guard !data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return data }
        return try Images.providerImage(data, suffix: ".png", maxBytes: .max, maxSide: 8192).data
    }
}
