import AppKit
import PrevisCore
import SwiftUI

extension ModelRow {
    /// A first-use notice also follows the model outside the training picker.
    var firstUseLicence: License? {
        license.showBeforeFirstUse ? license : nil
    }
}

struct ModelLicenceNotice: View {
    let licence: ModelRow.License

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(licence.notice).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            if let url = URL(string: licence.url) {
                Link(licence.name, destination: url).foregroundStyle(StudioStyle.accent)
            }
        }.font(.callout)
    }

    /// A reference editor or the rental sheet may already be presented. A native window alert can be read
    /// above either one and leaves its link available without closing the notice or starting the job.
    @MainActor static func review(_ licence: ModelRow.License) async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Model licence"
        alert.informativeText = licence.notice
        if let url = URL(string: licence.url) {
            let link = NSHostingView(rootView: Link(licence.name, destination: url))
            link.frame.size = link.fittingSize
            alert.accessoryView = link
        }
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return await accepted(alert)
    }

    /// Shows the alert as a sheet on the frontmost window. With no window to attach to (every window closed
    /// or minimised) it is shown on its own, so the question is still asked instead of counting as declined.
    @MainActor private static func accepted(_ alert: NSAlert) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard var window = NSApp.keyWindow ?? NSApp.mainWindow else {
            NSApp.activate()
            return alert.runModal() == .alertFirstButtonReturn && !Task.isCancelled
        }
        while let sheet = window.attachedSheet {
            window = sheet
        }
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel) }
        }
        return response == .alertFirstButtonReturn && !Task.isCancelled
    }

    /// Asked once per Runpod account, before the first serverless RefPack build creates its endpoint.
    @MainActor static func reviewRefPackEndpoint() async -> Bool {
        let alert = NSAlert()
        alert.messageText = "Build on your Runpod account"
        alert.informativeText = "No cloud GPU is running, so ConceptStudio will create a serverless build "
            + "endpoint on your Runpod account and build the RefPack there. The endpoint costs nothing while "
            + "idle; each build is billed for the seconds its GPU runs. You can delete the endpoint at any time "
            + "in the Runpod console."
        alert.addButton(withTitle: "Create and Build")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        return await accepted(alert)
    }
}

/// The managed renderer fetches gated weights with the template's Hub account.
struct LTXRenderAccess: View {
    var body: some View {
        if let row = ModelTable.shared.row(id: ShotRenderModel.ltx25.rawValue) {
            if let licence = row.firstUseLicence {
                DisclosureGroup("LTX-2.5 model licence") { ModelLicenceNotice(licence: licence) }
            }
            if let url = row.huggingFaceURL {
                Link("Review LTX-2.5 access on Hugging Face", destination: url)
            }
        }
    }
}

extension GPUWorkspace {
    enum ModelUse: String { case training, referenceBuild, renderRental }

    func reviewRenderLicence() async -> Bool {
        await reviewLicence(for: .renderRental, model: modelTable.nativeRecipeRow(.minimaxH3))
    }

    func reviewSelectedTrainingLicence() async -> Bool {
        let selected = baseModel
        return await reviewLicence(for: .training, model: selectedLicenceRow) && baseModel == selected
    }

    func reviewLicence(for use: ModelUse, model: ModelRow?) async -> Bool {
        guard let licence = model?.firstUseLicence, let present = compute?.presentLicenceNotice else { return true }
        let key = "ConceptStudio.modelNotice.\(use.rawValue).\(licence.id)"
        if preferences.bool(forKey: key) { return true }
        guard await present(licence), !Task.isCancelled else { return false }
        preferences.set(true, forKey: key)
        return true
    }
}
