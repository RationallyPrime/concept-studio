import ShotsMedia
import SwiftUI

struct ReferenceBuildOptions: View {
    @Binding var config: ConceptReferenceConfig

    private var showsVideoSettings: Bool {
        config.role == .motion || config.role == .video || config.role == .reference
    }

    var body: some View {
        StudioSection(title: "RefPack settings") {
            if let licence = ModelTable.shared.nativeRecipeRow(.minimaxH3)?.firstUseLicence {
                ModelLicenceNotice(licence: licence)
            }
            DisclosureGroup(showsVideoSettings ? "Image area and video settings" : "Image area") {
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
                            + "One to three clean views per subject is enough; the model accepts up to 9."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    if showsVideoSettings {
                        Picker("Video frame alignment", selection: $config.videoFramePolicy) {
                            ForEach(RefPackVideoFramePolicy.allCases) { policy in Text(policy.title).tag(policy) }
                        }
                    }
                }
                .padding(.top, 8)
            }
        }
    }
}
