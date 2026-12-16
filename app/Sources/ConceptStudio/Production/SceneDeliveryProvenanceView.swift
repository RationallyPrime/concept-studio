import AppKit
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

/// Pre-delivery provenance inspection panel inside SceneExportSheet.
/// Shows active cut engines, model terms, ancestors, references/adapters, and unknown entries without blocking by
/// geography.
struct SceneDeliveryProvenanceSection: View {
    let report: SceneDeliveryProvenance
    @State private var expanded = false
    @State private var savedNotice: String?
    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Model & media provenance", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                Spacer()
                Button("Save receipt…") { saveReceipt() }
                    .controlSize(.small)
            }
            Text(report.disclaimer)
                .font(.caption)
                .foregroundStyle(InstantPrint.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)

            if !report.enginesUsed.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(report.enginesUsed) { engine in
                        engineRow(engine)
                    }
                }
            }

            if !report.unknownEntries.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        "\(report.unknownEntries.count) unknown provenance "
                            + (report.unknownEntries.count == 1 ? "entry" : "entries"),
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.callout.weight(.semibold))
                    ForEach(report.unknownEntries) { entry in
                        Text("• \(entry.placementOrdinal). \(entry.shotName): \(entry.detail)")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.attentionWash, in: RoundedRectangle(cornerRadius: 5))
            }

            DisclosureGroup("Active placements (\(report.placements.count))", isExpanded: $expanded) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(report.placements) { placement in
                            placementRow(placement)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 150)
            }
            .font(.callout)

            if let savedNotice {
                Text(savedNotice).font(.caption).foregroundStyle(InstantPrint.inkSecondary)
            }
            if let saveError {
                Text(saveError).font(.caption).foregroundStyle(InstantPrint.attentionText)
            }
        }
        .padding(11)
        .background(InstantPrint.chip.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
    }

    private func engineRow(_ engine: SceneDeliveryProvenance.EngineSummary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(engine.displayName) · \(engine.variants.joined(separator: ", "))")
                .font(.callout.weight(.medium))
            if let licenseName = engine.licenseName {
                if let urlString = engine.licenseURL, let url = URL(string: urlString) {
                    Link(licenseName, destination: url).font(.caption)
                } else {
                    Text(licenseName).font(.caption).foregroundStyle(InstantPrint.inkSecondary)
                }
            }
        }
    }

    private func placementRow(_ placement: SceneDeliveryProvenance.PlacementReport) -> some View {
        let range = "frames \(placement.inFrame)–\(placement.outFrameExclusive)"
        let title = "\(placement.ordinal). \(placement.shotName) · \(range)"
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(placement.engineName) (\(placement.variant))")
                .font(.caption.weight(.semibold))
            if !placement.ancestors.isEmpty {
                let chain = placement.ancestors.map { "\($0.relation): \($0.engineName) (\($0.variant))" }
                    .joined(separator: "; ")
                Text("Ancestors: \(chain)").font(.caption2).foregroundStyle(InstantPrint.inkSecondary)
            }
            if !placement.adapters.isEmpty {
                let names = placement.adapters.map { adapter in
                    let status = adapter.checkpointVerified ? "verified" : "unverified"
                    return "\(adapter.slot) (\(status))"
                }.joined(separator: ", ")
                Text("Adapters: \(names)").font(.caption2).foregroundStyle(InstantPrint.inkSecondary)
            }
            if !placement.references.isEmpty {
                let refs = placement.references.map { ref in
                    let note = ref.provenanceNote ?? ref.role
                    return "\(ref.slot) (\(note))"
                }.joined(separator: ", ")
                Text("References: \(refs)").font(.caption2).foregroundStyle(InstantPrint.inkSecondary)
            }
        }
    }

    private func saveReceipt() {
        saveError = nil
        savedNotice = nil
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "\(report.sceneName)-provenance.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.writeReceipt(to: url)
            savedNotice = "Saved local provenance receipt: \(url.lastPathComponent)"
        } catch {
            saveError = StudioSession.describe(error)
        }
    }
}
