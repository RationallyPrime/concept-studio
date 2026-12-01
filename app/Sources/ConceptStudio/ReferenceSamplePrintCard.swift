import ConceptCore
import SwiftUI

struct ReferenceSamplePrintCard: View {
    let image: ProjectImage
    let selected: Bool
    let analysis: ImageAnalysis?
    let angle: FaceAngleBucket?
    let isSoloMatch: Bool
    let hasMask: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            VStack(alignment: .leading, spacing: 0) {
                TrainingTargetPreview(url: image.url, fill: true)
                    .frame(maxWidth: .infinity).frame(height: 112).clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text(image.id).font(.caption.weight(.medium)).foregroundStyle(InstantPrint.ink)
                        .lineLimit(1).truncationMode(.middle)
                    if let analysis, analysis.width > 0 {
                        Text("\(analysis.width) × \(analysis.height)")
                            .font(.caption2).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
                    }
                    HStack(spacing: 4) {
                        if let angle, angle != .unknown { badge(angle.title) }
                        if isSoloMatch { badge("Solo") }
                        if hasMask { badge("Mask") }
                    }
                }
                .padding(6)
            }
            .padding([.horizontal, .top], 5)
            .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.10), radius: 2, x: 0, y: 1)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(InstantPrint.developer, lineWidth: 2).padding(-2)
                }
            }
            .environment(\.colorScheme, .light)
        }
        .buttonStyle(.plain).accessibilityLabel("\(image.id), \(selected ? "selected" : "not selected")")
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(InstantPrint.chipText)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 3))
    }
}
