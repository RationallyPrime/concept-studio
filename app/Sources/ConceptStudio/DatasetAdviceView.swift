import ConceptCore
import SwiftUI

/// The advice, with the samples it names beside what it says about them. Only the person's press excludes or crops.
struct DatasetAdviceView: View {
    @Bindable var session: StudioSession
    let advice: DatasetAdvice
    let edit: (ProjectImage) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            line(advice.summary)
            ForEach(Array(advice.suggestions.enumerated()), id: \.offset) { _, suggestion in
                line("• " + suggestion.advice)
                ForEach(suggestion.samples, id: \.self) { name in
                    if let image = session.project?.allMedia.first(where: { $0.id == name }) { row(image) }
                }
            }
            if let sampled = advice.sampled { line(sampled) }
        }
        .frame(maxWidth: 740, alignment: .leading)
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ image: ProjectImage) -> some View {
        let included = session.project?.isIncluded(image.id) == true
        let isVideo = Sources.isVideo(Sources.suffix(of: image.id))
        return HStack(spacing: 10) {
            TrainingTargetPreview(url: image.url, fill: true).frame(width: 48, height: 48).clipped()
                .opacity(included ? 1 : 0.55)
            Text(image.id).font(.callout).lineLimit(1).truncationMode(.middle).help(image.id)
            if !included {
                Text("Excluded").font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            Spacer(minLength: 8)
            Button(included ? "Exclude" : "Include") { session.includeMedia(image.id, included: !included) }
                .accessibilityLabel("\(included ? "Exclude" : "Include") \(image.id)")
            Button(isVideo ? "Trim…" : "Crop…") { edit(image) }
                .disabled(!included)
                .accessibilityLabel("\(isVideo ? "Trim" : "Crop") \(image.id)")
        }
        .padding(.leading, 16)
        .disabled(session.busy || session.editing)
    }
}
