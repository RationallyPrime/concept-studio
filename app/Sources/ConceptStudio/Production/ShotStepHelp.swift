import SwiftUI

enum ShotStepHelp {
    static let advanced = "Show the extra shot settings. Hiding them keeps their values in the render."
    static let production = "Name the shot so you can find it in the scene. Run notes stay with the render."
    static let direction = "Choose the look and describe what the camera sees."
        + " The shot follows the Blockout draft until you edit it."
    static let audio = "Describe sounds in the scene under Soundscape and the score under Music so the take"
        + " can use both."
    static let references = "Name what each reference shows so the model can match people and places to the shot."
    static let negative = "Describe what the take should avoid."
        + " Turn on NAG and use Strength to set how strongly it steers away."
    static let generation = "Choose the frame shape, pixel count and length of the take."
        + " More pixels can show finer detail and take more work to generate."
    static let speed = "Choose how many steps the model takes to build the shot."
        + " More steps take longer and may give a different result."
    static let seed = "Leave this empty for a new starting point each take."
        + " Use the same number to compare changes from the same starting point."
    static let feta = "FETA changes how strongly frames influence one another. Weight sets the size of that adjustment."
    static let sampling = "Choose how the model builds the take from noise."
        + " The sampler, noise schedule and speed adapter affect detail and rendering time."

    static let cast = "Add the people, outfits, objects and places this shot needs. Select one to choose its "
        + "RefPack or adapter."
    static let pictures = "Preview this asset’s RefPack text and source media."
    static let method = "Bring this asset in through its built RefPack or a trained adapter."
    static let adapter = "Choose a saved checkpoint from the training run. Strength sets how much the adapter "
        + "influences the result."
    static let referencePack = "Choose the built RefPack that guides this participant’s appearance. Its RefPack text "
        + "is reused automatically."
    static let clipUse = "Choose what this shot takes from the clip. The same clip can be used another way in "
        + "another shot. Its description in Cast & World stays the same."
    static let referenceLabels = "RefPack text is carried automatically by each RefPack."
    static let wears = "The outfits this appearance wears. Change them in Cast & World, or use another "
        + "appearance in this shot."
    static let frameSource = "Choose what guides the selected frame, or leave it open. Starting from the previous "
        + "shot’s last frame helps the two shots join."
    static let frameWells = "Select the first or last frame to change the image that guides that end of the shot."
    static let blocking = "Use the planned positions and movement of the cast to guide the take."
    static let blockingPreview = "Play the planned movement or scrub to a frame to check where the cast and camera are."
    static let blockingSettings = "Set when and how strongly the take follows the blocking. Choose the frame carried "
        + "into the next shot and how closely its colour matches the opening frame."
    static let takes = "Each take is one attempt at this shot. Select one to see its progress or watch its movie."
    static let takePreview = "Watch the selected take to decide whether to use it in the scene, compare it with "
        + "another attempt or repair a section."
    static let finishing = "Finish the chosen take after you pick it. Finished size doubles its width and height, "
        + "and Smooth motion adds in-between frames so it plays at 48 frames per second."
    static let takeDetails = "See the settings, inputs and files for this take to trace how it was made."
}

/// One visible hover target carries the same explanation into the accessibility tree.
struct ShotInfo: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Image(systemName: "info.circle")
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .padding(2)
            .contentShape(Rectangle())
            .help(text)
            .accessibilityLabel(text)
            .accessibilityIdentifier("shot-setting-info")
    }
}
