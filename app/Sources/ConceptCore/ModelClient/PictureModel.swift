import Foundation

/// The picture models Studio can ask. Each raw value is the name its lab's API uses.
public enum PictureModel: String, Codable, CaseIterable, Sendable {
    case sunburst = "gpt-image-2.6-sunburst"
    case flare = "gpt-image-2.6-flare"
    case banana = "gemini-nano-banana-3"
    case imagine = "grok-imagine-image-2.0"
    case muse = "muse-image-2.0"

    public var traits: PictureTraits {
        switch self {
        case .sunburst: Self.gptImage("Sunburst")
        case .flare: Self.gptImage("Flare")
        case .banana:
            PictureTraits(
                title: "Nano Banana 3", provider: .google, lab: "Google", maxPictures: 14,
                resolutions: [.one, .two, .four, .eight]
            )
        // https://docs.grok.com/developers/model-capabilities/images/generation and /multi-image-editing
        case .imagine:
            PictureTraits(
                title: "Grok Imagine", provider: .xai, lab: "xAI", maxPictures: 5,
                qualities: [.low, .medium], resolutions: [.one, .oneAndHalf, .two],
                pictureNames: "Name a picture as <IMAGE_0> for Picture 1, <IMAGE_1> for Picture 2, and so on.",
                usdPerPictureSent: 0.01,
                priceNote: "for the result and the pictures you send, at xAI’s list price."
            )
        // https://dev.meta.ai/docs/muse-image
        case .muse:
            PictureTraits(
                title: "Muse Image", provider: .meta, lab: "Meta", maxPictures: 10, exactPixels: true,
                pictureNames: "Name a picture as @Image1 for Picture 1, @Image2 for Picture 2, and so on.",
                priceNote: "at Meta’s list price for each picture it returns."
            )
        }
    }

    private static func gptImage(_ title: String) -> PictureTraits {
        PictureTraits(
            title: title, provider: .openai, lab: "OpenAI", maxPictures: 16, marksAreas: true, transparent: true,
            qualities: [.low, .medium, .high, .xhigh, .max], exactPixels: true, guide: "Sunburst"
        )
    }

    public var provider: Provider {
        traits.provider
    }

    public var title: String {
        traits.title
    }

    /// One model's traits for each lab that makes pictures, in the alphabetical order of the labs.
    public static var labs: [PictureTraits] {
        allCases.map(\.traits)
            .reduce(into: [PictureTraits]()) { labs, traits in
                if !labs.contains(where: { $0.provider == traits.provider }) { labs.append(traits) }
            }
            .sorted { $0.lab.localizedCaseInsensitiveCompare($1.lab) == .orderedAscending }
    }
}

/// What one picture model takes and offers, from its lab's documentation. A model has only the controls listed here.
public struct PictureTraits: Sendable {
    public let title: String
    public let provider: Provider
    /// The lab's name on buttons.
    public let lab: String
    /// How many pictures can be sent with a direction.
    public let maxPictures: Int
    public var marksAreas = false
    public var transparent = false
    public var qualities: [PictureRecipe.Quality] = []
    public var resolutions: [PictureRecipe.Resolution] = []
    /// The frame is asked for in pixels, so the menu shows them.
    public var exactPixels = false
    /// The prompting guide in Studio that Improve prompt follows.
    public var guide = "Plain"
    /// What the model that rewrites a direction should call the pictures in it.
    public var pictureNames = "Number the pictures as their labels do."
    /// What the lab adds to the price for each picture sent.
    public var usdPerPictureSent = 0.0
    /// What follows the price on screen.
    public var priceNote = "for the result. Inputs, reasoning and previews may cost extra."

    /// Said before a picture is asked for, so nobody learns it from an error.
    public var limits: String {
        let cannot = [
            marksAreas ? nil : "use marks you draw",
            transparent ? nil : "make a transparent background",
        ].compactMap(\.self)
        let takes = "\(title) takes up to \(maxPictures) pictures."
        return cannot.isEmpty ? takes : takes + " It can’t " + cannot.joined(separator: " or ") + "."
    }
}
