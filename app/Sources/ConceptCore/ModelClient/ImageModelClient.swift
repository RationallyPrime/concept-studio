import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum PictureModel: String, Codable, CaseIterable, Sendable {
    case sunburst = "gpt-image-2.6-sunburst"
    case flare = "gpt-image-2.6-flare"
    case banana = "gemini-nano-banana-3"

    public var provider: Provider {
        self == .banana ? .google : .openai
    }

    public var title: String {
        switch self {
        case .sunburst: "Sunburst"
        case .flare: "Flare"
        case .banana: "Nano Banana 3"
        }
    }
}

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
        case one = "1K", two = "2K", four = "4K", eight = "8K"
        var tokens: Double {
            switch self {
            case .one: 1120
            case .two: 1680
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

    public var outputUSD: Double {
        let tokens = model == .banana ? resolution.tokens : quality.tokens(shape)
        return tokens * 30 / 1_000_000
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
        let providers = try [Provider.openai, .google].filter {
            try keys.apiKey(for: $0)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return PictureModel.allCases.filter { providers.contains($0.provider) }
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
        guard inputs.count <= (provider == .google ? 14 : 16) else {
            throw ConfigurationError("Too many pictures for \(recipe.model.title). Remove some references.")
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
        let request: URLRequest
        if provider == .openai {
            request = try Self.openAI(recipe, inputs, markup, key, stream)
        } else {
            guard !recipe.transparent, markup == nil else {
                throw ConfigurationError("Nano Banana requires an opaque output and no markup.")
            }
            request = try Self.google(recipe, inputs, key)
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
