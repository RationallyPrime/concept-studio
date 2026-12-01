import AppKit
import SwiftUI

struct SceneBundleSheet: View {
    @Bindable var session: StudioSession
    @Environment(\.dismiss) private var dismiss

    @State private var sceneName = "scene-01"
    @State private var selectedBuildIDs: [String] = []
    @State private var exportedBundleURL: URL?
    @State private var exportedMap: SceneReferenceMap?
    @State private var copiedTagMap = false
    @State private var errorText = ""

    private var availableAssets: [BuiltReferenceAsset] {
        guard let project = session.project else { return [] }
        return session.projectState.latestBuiltReferenceAssetsBySlug.filter {
            $0.hasAvailableRefPack(in: project.directory)
        }
    }

    private var selectedAssets: [BuiltReferenceAsset] {
        selectedBuildIDs.compactMap { id in availableAssets.first { $0.buildID == id } }
    }

    private var sanitizedSlug: String {
        ReferenceAssetSlug.sanitize(sceneName)
    }

    private var previewResult: Result<SceneReferenceMap, Error>? {
        guard let project = session.project, !selectedAssets.isEmpty else { return nil }
        let inputs = ReferenceAssetSafetensors.bundleInputs(for: selectedAssets, in: project.directory)
        return Result {
            try ReferenceAssetSafetensors.previewSceneMap(entries: inputs, bundleName: sanitizedSlug)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                if availableAssets.isEmpty {
                    StudioNotice(
                        "Build at least one RefPack from Concepts before assembling a scene bundle. "
                            + "Scene bundling merges existing RefPacks locally on your Mac with zero GPU cost."
                    )
                } else {
                    sceneNameSection
                    assetSelectionSection
                    previewSection
                }
                if let exportedBundleURL {
                    exportedBanner(exportedBundleURL)
                }
                if !errorText.isEmpty {
                    StudioNotice(errorText, symbol: "exclamationmark.triangle")
                }
            }
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footerBar }
        .frame(minWidth: 680, idealWidth: 780, minHeight: 520, idealHeight: 620)
        .tint(StudioStyle.accent)
        .onAppear {
            if selectedBuildIDs.isEmpty {
                selectedBuildIDs = availableAssets.map(\.buildID)
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Assemble scene reference bundle")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(
                "Merge built RefPacks into one self-contained .references.safetensors bundle on this Mac. "
                    + "Identical files are deduplicated before native H3 tags are assigned. No cloud GPU is used."
            )
            .foregroundStyle(StudioStyle.supportingText)
            .fixedSize(horizontal: false, vertical: true)
            StudioTermsHelp(terms: [.safetensors, .tokens])
        }
    }

    private var sceneNameSection: some View {
        StudioSection(
            title: "Bundle name",
            subtitle: "Saved as \(sanitizedSlug)\(ReferenceAssetPaths.referencesSuffix) "
                + "with a matching reference-map.json."
        ) {
            TextField("Scene bundle name", text: $sceneName)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Scene bundle name")
        }
    }

    private var assetSelectionSection: some View {
        StudioSection(
            title: "RefPack assets (\(selectedAssets.count) of \(availableAssets.count) selected)",
            subtitle: "Selection order determines subject numbering; native H3 presentation always orders images, "
                + "then videos, then audio."
        ) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(availableAssets) { asset in
                    assetRow(asset)
                }
            }
        }
    }

    private func assetRow(_ asset: BuiltReferenceAsset) -> some View {
        let isSelected = selectedBuildIDs.contains(asset.buildID)
        return Toggle(isOn: Binding(
            get: { isSelected },
            set: { checked in
                if checked {
                    if !selectedBuildIDs.contains(asset.buildID) { selectedBuildIDs.append(asset.buildID) }
                } else {
                    selectedBuildIDs.removeAll { $0 == asset.buildID }
                }
                exportedBundleURL = nil
                copiedTagMap = false
            }
        )) {
            HStack(spacing: 10) {
                if let project = session.project, let preview = asset.previewURL(in: project.directory) {
                    PhotoView(url: preview, fill: true)
                        .frame(width: 44, height: 34).clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(asset.receipt.name).fontWeight(.semibold)
                        PrintStateChip(state: .other(asset.receipt.role.displayName))
                        if asset.audioRefPackArtifact != nil {
                            PrintStateChip(state: .other("+ Audio"))
                        }
                    }
                    Text("\(asset.slug) · \(asset.totalRefPackTokens) tok")
                        .font(.caption).monospacedDigit()
                        .foregroundStyle(StudioStyle.supportingText)
                }
                Spacer(minLength: 8)
            }
        }
        .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var previewSection: some View {
        switch previewResult {
        case nil:
            EmptyView()
        case let .failure(error):
            StudioNotice(StudioSession.describe(error), symbol: "exclamationmark.triangle")
        case let .success(map):
            StudioSection(title: "Post-merge H3 tag map") {
                HStack(spacing: 10) {
                    let overBudget = map.totalTokens > ReferenceBudgetSummary.h3Ceiling
                    PrintStateChip(
                        state: overBudget
                            ? .attention("\(map.totalTokens) / \(ReferenceBudgetSummary.h3Ceiling) tok")
                            : .other("\(map.totalTokens) / \(ReferenceBudgetSummary.h3Ceiling) tok")
                    )
                    Text("\(map.visualTokens) visual · \(map.audioTokens) audio · target \(map.target)")
                        .font(.callout).monospacedDigit()
                        .foregroundStyle(StudioStyle.supportingText)
                    Spacer()
                    Button(copiedTagMap ? "Copied" : "Copy tag map", systemImage: "doc.on.doc") {
                        copyToPasteboard(map.copyableTagSummary)
                        copiedTagMap = true
                    }
                }
                if map.deduplicatedCount > 0 {
                    StudioNotice(
                        "\(map.deduplicatedCount) duplicate RefPack input(s) were deduplicated before numbering."
                    )
                }
                if let warning = map.allowRawPromptWarning {
                    StudioNotice(warning, symbol: "exclamationmark.triangle")
                }
                PrintPanel(padding: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(map.groups) { group in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(group.primaryTag)
                                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                                    .foregroundStyle(InstantPrint.ink)
                                if let alias = group.roleAlias, alias != group.primaryTag {
                                    Text("(\(alias))")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(InstantPrint.inkSecondary)
                                }
                                Text("\(group.name) → \(group.mediaTags.joined(separator: ", "))")
                                    .font(.callout)
                                    .foregroundStyle(InstantPrint.ink)
                                Spacer()
                                Text("\(group.tokens) tok")
                                    .font(.caption).monospacedDigit()
                                    .foregroundStyle(InstantPrint.inkSecondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func exportedBanner(_ url: URL) -> some View {
        HStack(spacing: 12) {
            StudioNotice("Saved \(url.lastPathComponent) and matching reference-map.json.", symbol: "checkmark.circle")
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if let map = exportedMap {
                    Button(copiedTagMap ? "Copied" : "Copy tag map") {
                        copyToPasteboard(map.copyableTagSummary)
                        copiedTagMap = true
                    }
                }
                Button("Export scene bundle", systemImage: "shippingbox") {
                    exportBundle()
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedAssets.isEmpty || session.project == nil)
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .background(InstantPrint.ground)
    }

    private func exportBundle() {
        guard let project = session.project else { return }
        errorText = ""
        copiedTagMap = false
        do {
            let inputs = ReferenceAssetSafetensors.bundleInputs(for: selectedAssets, in: project.directory)
            let bundleURL = ReferenceAssetPaths.bundleFileURL(sceneSlug: sanitizedSlug, in: project.directory)
            let mapURL = ReferenceAssetPaths.bundleMapURL(sceneSlug: sanitizedSlug, in: project.directory)
            let map = try ReferenceAssetSafetensors.assembleSceneBundle(
                entries: inputs,
                outputURL: bundleURL,
                bundleName: sanitizedSlug,
                writeMapURL: mapURL
            )
            exportedBundleURL = bundleURL
            exportedMap = map
        } catch {
            errorText = StudioSession.describe(error)
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
