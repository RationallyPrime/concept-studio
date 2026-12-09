import SwiftUI

struct ReferenceBuildOptions: View {
    @Binding var config: ConceptReferenceConfig
    var maskCount = 0
    var canRestoreMasks = false

    var body: some View {
        StudioSection(title: "Export formats") {
            if let licence = ModelTable.shared.nativeRecipeRow(.minimaxH3)?.firstUseLicence {
                ModelLicenceNotice(licence: licence)
            }
            Toggle(
                "Build RefPack (.safetensors — primary for ComfyUI RefPacks & H3Forge)",
                isOn: $config.includeRefPack
            )
            Toggle(
                "Build v5 RefMod bundle (.safetensors)",
                isOn: $config.includeRefMod
            )
            if config.includeRefMod, maskCount > 0 || canRestoreMasks {
                Toggle(
                    "Apply masks to v5 RefMod (\(maskCount) available)",
                    isOn: $config.useMasksForRefMod
                )
                Text("RefMod masks blur the background. Cutting onto white performed better in our test.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            DisclosureGroup("Resolution, token ceiling and video settings") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("RefPack image area", selection: $config.referenceMegapixels) {
                        Text("0.2 MP (poses only)").tag(0.2)
                        Text("0.3 MP").tag(0.3)
                        Text("0.5 MP (match 0.5 MP shots)").tag(0.5)
                        Text("0.7 MP (match 0.7 MP shots, default)").tag(0.7)
                        Text("1.0 MP (match 1.0 MP shots)").tag(1.0)
                        if ![0.2, 0.3, 0.5, 0.7, 1.0].contains(config.referenceMegapixels) {
                            Text("\(config.referenceMegapixels.formatted()) MP").tag(config.referenceMegapixels)
                        }
                    }
                    Text(
                        "Set the image area to your shot's base size. ComfyUI's MiniMax H3 reference template and "
                            + "H3-Turbo match each reference's area to the output canvas and never upscale it. "
                            + "That template advises 1 to 3 references per subject, primary identity image first; "
                            + "the model accepts up to 9."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    Picker("RefMod short-edge cap", selection: $config.refModResolution) {
                        Text("512 px").tag(512)
                        Text("768 px").tag(768)
                        Text("1024 px (MiniMaxH3Mod default)").tag(1024)
                        if ![512, 768, 1024].contains(config.refModResolution) {
                            Text("\(config.refModResolution) px").tag(config.refModResolution)
                        }
                    }
                    Picker("RefMod max tokens", selection: $config.refModMaxTokens) {
                        Text("5,120 tokens (MiniMaxH3Mod default)").tag(5120)
                        Text("8,192 tokens").tag(8192)
                        Text("No ceiling (0)").tag(0)
                        if ![0, 5120, 8192].contains(config.refModMaxTokens) {
                            Text("\(config.refModMaxTokens) tokens").tag(config.refModMaxTokens)
                        }
                    }
                    Text(
                        "The RefMod resolution and token defaults are the MiniMaxH3Mod author's "
                            + "(ref_resolution 1024, max_tokens 5120, 0 disables). "
                            + "The H3 model itself publishes no ceiling."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    if config.includeRefMod, config.useMasksForRefMod {
                        HStack {
                            Text("Mask background retention: \(String(format: "%.2f", config.backgroundRetention))")
                                .monospacedDigit()
                            Slider(value: $config.backgroundRetention, in: 0 ... 1, step: 0.05)
                        }
                    }
                    Picker("Video frame alignment", selection: $config.videoFramePolicy) {
                        ForEach(RefPackVideoFramePolicy.allCases) { policy in Text(policy.title).tag(policy) }
                    }
                }
                .padding(.top, 8)
            }
        }
    }
}
