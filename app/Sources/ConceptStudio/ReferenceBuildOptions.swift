import SwiftUI

struct ReferenceBuildOptions: View {
    @Binding var config: ConceptReferenceConfig
    var maskCount = 0
    var canRestoreMasks = false

    var body: some View {
        StudioSection(title: "Export formats") {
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
                        Text("0.2 MP (compact)").tag(0.2)
                        Text("0.3 MP (RefPacks default)").tag(0.3)
                        Text("0.5 MP (detailed)").tag(0.5)
                        Text("1.0 MP (high)").tag(1.0)
                        if ![0.2, 0.3, 0.5, 1.0].contains(config.referenceMegapixels) {
                            Text("\(config.referenceMegapixels.formatted()) MP").tag(config.referenceMegapixels)
                        }
                    }
                    Picker("RefMod short-edge cap", selection: $config.refModResolution) {
                        Text("512 px").tag(512)
                        Text("768 px").tag(768)
                        Text("1024 px (default)").tag(1024)
                        if ![512, 768, 1024].contains(config.refModResolution) {
                            Text("\(config.refModResolution) px").tag(config.refModResolution)
                        }
                    }
                    Picker("RefMod max tokens", selection: $config.refModMaxTokens) {
                        Text("5,120 tokens (default)").tag(5120)
                        Text("8,192 tokens").tag(8192)
                        Text("Unlimited (0)").tag(0)
                        if ![0, 5120, 8192].contains(config.refModMaxTokens) {
                            Text("\(config.refModMaxTokens) tokens").tag(config.refModMaxTokens)
                        }
                    }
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
