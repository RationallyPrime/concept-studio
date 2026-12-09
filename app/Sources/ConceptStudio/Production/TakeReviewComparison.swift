import SwiftUI

struct TakeReviewComparison: View {
    let takes: [TakeRecord]
    let title: (UUID) -> String
    let advanced: Bool
    let projectDirectory: URL
    @State private var settings: TakeRecord?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.vertical, .horizontal])
                ForEach(takes) { take in Text(title(take.id)).bold() }
            }
            Divider()
            row("Recipe") { $0.request.recipeID.title }
            Divider()
            if advanced {
                row("Seed") { String($0.request.seed) }
                Divider()
            }
            GridRow {
                Text("Settings").foregroundStyle(InstantPrint.frameMuted)
                ForEach(takes) { take in
                    Button { settings = take } label: { Text("As made").underline() }
                        .buttonStyle(.plain).help("Inspect original settings for \(title(take.id))")
                }
            }
            Divider()
            row("Cost") { take in
                take.cost.gpuCost?.formatted(.currency(code: take.cost.currency)) ?? "Unmeasured"
            }
        }
        .font(.subheadline).monospacedDigit()
        .popover(item: $settings) { take in
            ScrollView {
                TakeSettingsDetails(take: take, projectDirectory: projectDirectory, advanced: advanced).padding(18)
            }
            .frame(width: 460, height: 380)
        }
    }

    private func row(_ label: String, _ value: @escaping (TakeRecord) -> String) -> some View {
        GridRow {
            Text(label).foregroundStyle(InstantPrint.frameMuted)
            ForEach(takes) { take in Text(value(take)) }
        }
    }
}
