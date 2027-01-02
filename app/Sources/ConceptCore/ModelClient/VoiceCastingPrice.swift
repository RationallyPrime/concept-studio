import Foundation

/// What a lab charges for one spoken line, from its public price and model pages, in US dollars.
///
/// Check the pages again when a model here changes, and write down the day.
public enum VoiceCastingPrice: Equatable, Sendable {
    /// For a million tokens of text in and of sound out. Sound costs more than the words some models write beside it,
    /// so `sound` is the price of anything the model gives back.
    case tokens(words: Double, sound: Double, longestAnswer: Int, soundTokensPerSecond: Double)
    /// For a million characters of the words. The sound costs nothing more.
    case characters(Double)

    public static let checked = "2027-01-02"

    /// A token is at least one byte of text. Every request also carries Studio's own short instructions.
    private static let instructionBytes = 400

    /// Whether the price is known before the line is recorded.
    public var isExact: Bool {
        if case .characters = self { true } else { false }
    }

    /// What the lab charges for, in words.
    public var chargesFor: String {
        isExact ? "the characters in the lines" : "the words and the sound"
    }

    private static func asking(_ request: VoiceAuditionRequest, _ words: Double) -> Double {
        let bytes = request.lines.reduce(request.direction.utf8.count) { $0 + $1.utf8.count }
        return Double(bytes + instructionBytes) * words / 1_000_000
    }

    func most(for request: VoiceAuditionRequest) -> Double {
        switch self {
        case let .tokens(words, sound, longestAnswer, _):
            Self.asking(request, words) + Double(longestAnswer) * sound / 1_000_000
        case let .characters(price):
            Double(request.spokenText.unicodeScalars.count) * price / 1_000_000
        }
    }

    func estimate(for request: VoiceAuditionRequest, seconds: Double) -> Double {
        switch self {
        case let .tokens(words, sound, _, soundTokensPerSecond):
            min(
                most(for: request),
                Self.asking(request, words) + seconds * soundTokensPerSecond * sound / 1_000_000
            )
        case .characters:
            most(for: request)
        }
    }
}

public extension VoiceCastingProvider {
    /// Nil for a voice made on the Mac.
    var price: VoiceCastingPrice? {
        switch self {
        // https://developers.openai.com/api/docs/models/gpt-realtime-2.1 and /guides/realtime-costs
        case .openAI: .tokens(words: 4, sound: 64, longestAnswer: 32000, soundTokensPerSecond: 20)
        // https://aistudio.google.com/docs/pricing and /docs/models/gemini-3.8-flash-tts
        case .gemini: .tokens(words: 1, sound: 18, longestAnswer: 16384, soundTokensPerSecond: 25)
        // https://docs.grok.com/developers/pricing
        case .grok: .characters(15)
        case .local: nil
        }
    }
}

public extension VoiceAuditionRequest {
    /// The most one recording can cost: the longest answer the model can give, or the words themselves.
    var mostUSD: Double? {
        provider.price?.most(for: self)
    }

    /// About what a recording of this length cost.
    func estimatedUSD(seconds: Double) -> Double? {
        provider.price?.estimate(for: self, seconds: seconds)
    }
}
