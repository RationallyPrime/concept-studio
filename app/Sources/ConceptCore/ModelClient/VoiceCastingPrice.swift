import Foundation

/// What a lab charges for one spoken line, in US dollars for a million tokens, from its public price and model pages.
///
/// Check the pages again when a model here changes, and write down the day.
public struct VoiceCastingPrice: Equatable, Sendable {
    public static let checked = "2027-01-02"

    let words: Double
    /// Sound costs more than the words some models write beside it, so this is the price of anything it gives back.
    let sound: Double
    /// The longest answer the model can give.
    let longestAnswer: Int
    let soundTokensPerSecond: Double

    /// A token is at least one byte of text. Every request also carries Studio's own short instructions.
    private static let instructionBytes = 400

    private func asking(_ request: VoiceAuditionRequest) -> Double {
        let bytes = request.lines.reduce(request.direction.utf8.count) { $0 + $1.utf8.count }
        return Double(bytes + Self.instructionBytes) * words / 1_000_000
    }

    func most(for request: VoiceAuditionRequest) -> Double {
        asking(request) + Double(longestAnswer) * sound / 1_000_000
    }

    func estimate(for request: VoiceAuditionRequest, seconds: Double) -> Double {
        min(most(for: request), asking(request) + seconds * soundTokensPerSecond * sound / 1_000_000)
    }
}

public extension VoiceCastingProvider {
    /// Nil for a voice made on the Mac.
    var price: VoiceCastingPrice? {
        switch self {
        // https://developers.openai.com/api/docs/models/gpt-realtime-2.1 and /guides/realtime-costs
        case .openAI: .init(words: 4, sound: 64, longestAnswer: 32000, soundTokensPerSecond: 20)
        // https://aistudio.google.com/docs/pricing and /docs/models/gemini-3.8-flash-tts
        case .gemini: .init(words: 1, sound: 18, longestAnswer: 16384, soundTokensPerSecond: 25)
        case .local: nil
        }
    }
}

public extension VoiceAuditionRequest {
    /// The most one recording can cost: the longest answer the model can give.
    var mostUSD: Double? {
        provider.price?.most(for: self)
    }

    /// About what a recording of this length cost.
    func estimatedUSD(seconds: Double) -> Double? {
        provider.price?.estimate(for: self, seconds: seconds)
    }
}
