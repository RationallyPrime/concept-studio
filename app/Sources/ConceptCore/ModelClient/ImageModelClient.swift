import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct PictureRecipe: Sendable, Codable, Equatable {
    public enum Shape: String, CaseIterable, Codable, Sendable {
        case square = "1:1", portrait = "2:3", landscape = "3:2", vertical = "9:16", wide = "16:9"
        public var pixels: (width: Int, height: Int) {
            switch self {
            case .square: (1024, 1024)
            case .portrait: (1024, 1536)
            case .landscape: (1536, 1024)
            case .vertical: (1152, 2048)
            case .wide: (2048, 1152)
            }
        }

        /// The shape that loses least when it is cropped to `aspect` (width over height).
        public static func nearest(to aspect: Double) -> Self {
            func distance(_ shape: Self) -> Double {
                abs(log(Double(shape.pixels.width) / Double(shape.pixels.height) / aspect))
            }
            return allCases.min { distance($0) < distance($1) } ?? .wide
        }
    }

    public enum Quality: String, Codable, CaseIterable, Sendable {
        case low, medium, high, xhigh, max

        /// GPT Image 2.6 output estimate from the Images guide's token calculator.
        func tokens(_ shape: Shape) -> Double {
            let (edge, factor): (Double, Double) = switch self {
            case .low: (16, 4.2)
            case .medium: (24, 3.3)
            case .high: (48, 1)
            case .xhigh: (64, 1)
            case .max: (96, 1)
            }
            let (w, h) = shape.pixels
            let shorter = (edge * Double(Swift.min(w, h)) / Double(Swift.max(w, h))).rounded(.toNearestOrEven)
            return ceil(factor * ceil(edge * shorter * Double(2_000_000 + w * h) / 4_000_000))
        }
    }

    public enum Resolution: String, Codable, CaseIterable, Sendable {
        case one = "1K", oneAndHalf = "1.5K", two = "2K", four = "4K", eight = "8K"
        /// Nano Banana's output tokens. It has no 1.5K.
        var tokens: Double {
            switch self {
            case .one: 1120
            case .oneAndHalf, .two: 1680
            case .four: 3780
            case .eight: 11340
            }
        }
    }

    public var model: PictureModel
    public var shape: Shape = .square
    public var quality: Quality = .medium
    public var resolution: Resolution = .two
    public var transparent = false
    public var prompt = ""
    public init(model: PictureModel) {
        self.model = model
    }

    /// Moves a setting the model doesn't have to one it does.
    public mutating func fitModel() {
        let traits = model.traits
        if !traits.transparent { transparent = false }
        if !traits.qualities.isEmpty, !traits.qualities.contains(quality) { quality = .medium }
        if !traits.resolutions.isEmpty, !traits.resolutions.contains(resolution) { resolution = .two }
    }

    /// The lab's list price for one result, without what it adds for the pictures sent.
    public var outputUSD: Double {
        switch model {
        case .sunburst, .flare: return quality.tokens(shape) * 30 / 1_000_000
        case .banana: return resolution.tokens * 30 / 1_000_000
        case .imagine:
            // https://docs.grok.com/developers/pricing: by size at low quality, and 2 cents more at medium.
            let low = resolution == .one ? 0.04 : resolution == .oneAndHalf ? 0.05 : 0.06
            return low + (quality == .medium ? 0.02 : 0)
        // https://dev.meta.ai/docs/pricing-rate-limits
        case .muse: return 0.01
        }
    }

    public func usd(sending pictures: Int) -> Double {
        outputUSD + Double(pictures) * model.traits.usdPerPictureSent
    }
}

public struct PictureInput: Sendable {
    public let name: String
    public let png: Data
    public init(name: String, png: Data) {
        self.name = name; self.png = png
    }
}

public struct PictureReceipt: Codable, Sendable {
    public struct Source: Codable, Sendable {
        public let name: String
        public let sha256: String
        init(_ input: PictureInput) {
            name = input.name
            sha256 = SHA256.hash(data: input.png).map { String(format: "%02x", $0) }.joined()
        }
    }

    public let recipe: PictureRecipe
    public let inputs: [Source]
    public let markup: Data?
    public let width: Int
    public let height: Int
    public let requestID: String?
    public let seconds: Double
    public let usage: [String: Int]
    public let estimatedUSD: Double?
    public let created: Date
    /// The exact model that answered, when the provider says. `recipe.model` is the one asked for.
    public var servedModel: String?
    /// The rehearsal frame the picture was made from, when it was made from one.
    public var staging: Staging?

    public struct Staging: Codable, Sendable, Equatable {
        /// The shot's last frame rather than its first.
        public let last: Bool
        public let digest: String

        public init(last: Bool, digest: String) {
            self.last = last
            self.digest = digest
        }
    }
}

public struct GeneratedPicture: Sendable, Identifiable {
    public let id = UUID()
    public let png: Data
    public var receipt: PictureReceipt
}

public struct ImageModelClient: Sendable {
    public typealias Preview = @Sendable (Data) async -> Void
    let keys: any KeyStore
    let transport: any HTTPTransport

    public init(keys: any KeyStore, transport: any HTTPTransport = URLSessionTransport()) {
        self.keys = keys; self.transport = transport
    }

    public func availableModels() throws -> [PictureModel] {
        try PictureModel.allCases.filter {
            try keys.apiKey(for: $0.provider)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    public func generate(
        _ recipe: PictureRecipe,
        inputs: [PictureInput] = [],
        markup: Data? = nil,
        preview: Preview? = nil
    ) async throws -> GeneratedPicture {
        try Task.checkCancellation()
        let provider = recipe.model.provider
        guard let key = try keys.apiKey(for: provider)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { throw ModelError.missingKey(provider) }
        guard !recipe.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigurationError("Describe the picture you want.")
        }
        let traits = recipe.model.traits
        guard inputs.count <= traits.maxPictures else {
            throw ConfigurationError("Too many pictures for \(traits.title). Remove some references.")
        }
        guard traits.transparent || !recipe.transparent, traits.marksAreas || markup == nil else {
            throw ConfigurationError(traits.limits)
        }
        let sizes = try inputs.map { try Self.dimensions($0.png) }
        if let markup {
            guard let first = sizes.first, try Self.dimensions(markup) == first,
                  let source = CGImageSourceCreateWithData(markup as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  [.first, .last, .premultipliedFirst, .premultipliedLast].contains(image.alphaInfo) else {
                throw ConfigurationError("Use a transparent markup layer matching the first picture.")
            }
        }
        let start = Date()
        let stream = preview != nil && transport is any HTTPStreamingTransport
        let request = switch provider {
        case .google: try Self.google(recipe, inputs, key)
        case .xai: try Self.grok(recipe, inputs, key)
        case .meta: try Self.muse(recipe, inputs, key)
        default: try Self.openAI(recipe, inputs, markup, key, stream)
        }
        try Task.checkCancellation()
        let reply = try await receive(request, preview: provider == .openai ? preview : nil)
        let (width, height) = try Self.dimensions(reply.png)
        let receipt = PictureReceipt(
            recipe: recipe,
            inputs: inputs.map(PictureReceipt.Source.init),
            markup: markup,
            width: width,
            height: height,
            requestID: reply.id,
            seconds: Date().timeIntervalSince(start),
            usage: reply.usage,
            estimatedUSD: reply.cost(for: recipe),
            created: start,
            servedModel: reply.model
        )
        return GeneratedPicture(png: reply.png, receipt: receipt)
    }

    static func dimensions(_ png: Data) throws -> (Int, Int) {
        guard let src = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetType(src) as String? == UTType.png.identifier,
              let image = CGImageSourceCreateImageAtIndex(
                  src,
                  0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else {
            throw ConfigurationError("Expected a complete PNG picture.")
        }
        return (image.width, image.height)
    }

    private static func google(_ recipe: PictureRecipe, _ inputs: [PictureInput], _ key: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("2026-05-20", forHTTPHeaderField: "Api-Revision")
        request.httpMethod = "POST"
        let refs = inputs.map { ["type": "image", "mime_type": "image/png", "data": $0.png.base64EncodedString()] }
        let payload: [String: Any] = [
            "model": recipe.model.rawValue,
            "store": false,
            "input": [["type": "text", "text": recipe.prompt]] + refs,
            "response_format": [
                "type": "image",
                "mime_type": "image/png",
                "aspect_ratio": recipe.shape.rawValue,
                "image_size": recipe.resolution.rawValue,
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    private static func grok(_ recipe: PictureRecipe, _ inputs: [PictureInput], _ key: String) throws -> URLRequest {
        var fields: [String: Any] = [
            "model": recipe.model.rawValue,
            "prompt": recipe.prompt,
            "aspect_ratio": recipe.shape.rawValue,
            "resolution": recipe.resolution.rawValue.lowercased(),
            "quality": recipe.quality.rawValue,
            "response_format": "b64_json",
            "n": 1,
        ]
        let pictures = inputs.map { ["type": "image_url", "url": dataURL($0)] }
        // xAI takes one picture as `image` and several as `images`.
        if pictures.count == 1 { fields["image"] = pictures[0] }
        if pictures.count > 1 { fields["images"] = pictures }
        return try json(OpenAIResponsesClient.xAIBaseURL, inputs, fields, key)
    }

    private static func muse(_ recipe: PictureRecipe, _ inputs: [PictureInput], _ key: String) throws -> URLRequest {
        let (width, height) = recipe.shape.pixels
        var fields: [String: Any] = [
            "model": recipe.model.rawValue,
            "prompt": recipe.prompt,
            "size": "\(width)x\(height)",
            "output_format": "png",
            "response_format": "b64_json",
            "n": 1,
        ]
        if !inputs.isEmpty { fields["images"] = inputs.map { ["image_url": dataURL($0)] } }
        return try json(OpenAICompatibleClient.metaBaseURL, inputs, fields, key)
    }

    private static func dataURL(_ input: PictureInput) -> String {
        "data:image/png;base64," + input.png.base64EncodedString()
    }

    /// The Images paths, with pictures inside the JSON rather than as a form.
    private static func json(
        _ base: URL, _ inputs: [PictureInput], _ fields: [String: Any], _ key: String
    ) throws -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent(
            inputs.isEmpty ? "images/generations" : "images/edits"
        ))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        return request
    }

    private static func openAI(
        _ recipe: PictureRecipe,
        _ inputs: [PictureInput],
        _ markup: Data?,
        _ key: String,
        _ stream: Bool
    ) throws -> URLRequest {
        let path = inputs.isEmpty ? "generations" : "edits"
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/images/" + path)!)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let (w, h) = recipe.shape.pixels
        var fields: [String: Any] = [
            "model": recipe.model.rawValue,
            "prompt": recipe.prompt,
            "size": "\(w)x\(h)",
            "output_format": "png",
            "quality": recipe.quality.rawValue,
            "n": 1,
        ]
        if recipe.transparent { fields["background"] = "transparent" }
        if stream { fields["stream"] = true; fields["partial_images"] = 1 }
        if inputs.isEmpty {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        } else {
            let boundary = UUID().uuidString
            request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
            var data = Data()
            func part(_ name: String, _ body: Data, _ filename: String? = nil) {
                var header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\""
                if let filename { header += "; filename=\"\(filename).png\"\r\nContent-Type: image/png" }
                data.append(Data((header + "\r\n\r\n").utf8))
                data.append(body)
                data.append(Data("\r\n".utf8))
            }
            for (name, value) in fields {
                part(name, Data(String(describing: value).utf8))
            }
            for (index, input) in inputs.enumerated() {
                part("image[]", input.png, "image-\(index)")
            }
            if let markup { part("markup", markup, "markup") }
            data.append(Data("--\(boundary)--\r\n".utf8))
            request.httpBody = data
        }
        return request
    }
}
