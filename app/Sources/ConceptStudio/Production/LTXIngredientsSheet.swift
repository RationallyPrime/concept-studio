import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// Advanced's way into Ingredients from an LTX shot's Setup.
struct LTXIngredientsButton: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    @Binding var plan: ShotPlan
    let takes: [TakeRecord]
    let unrentedPrice: String
    @State private var presenting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button("Render with Ingredients…") { presenting = true }
            Text("Experimental. Uses this shot’s approved reference sheet. Nothing renders until you review it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $presenting) {
            LTXIngredientsSheet(
                session: session, project: project, scene: scene, shot: shot, plan: $plan, takes: takes,
                unrentedPrice: unrentedPrice
            )
        }
    }
}

/// Everything an Ingredients take will send, whether the rented pod can run it, and what it costs.
struct LTXIngredientsSheet: View {
    enum Readiness: Equatable {
        case checking
        case checked(JSONObject)
        case failed(String)
    }

    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    @Binding var plan: ShotPlan
    let takes: [TakeRecord]
    let unrentedPrice: String
    var transport: URLSession = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var approved: ShotReferenceSheet.Approved?
    @State private var problem: String?
    @State private var readiness = Readiness.checking
    @State private var checks = 0
    @State private var submitting = false
    @State private var failure: String?

    private struct Check: Equatable {
        let quote: ProductionOperationQuote?
        let count: Int
    }

    var body: some View {
        let quote = ProductionOperationQuote(rental: session.compute.rental)
        VStack(alignment: .leading, spacing: 14) {
            Text("Render with Ingredients").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let approved {
                        sheet(approved)
                        wording(approved)
                    } else if let problem {
                        Text(problem).foregroundStyle(InstantPrint.attentionText)
                        Text("Approve the sheet from Cast, under Reference sheet.").font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // Outside the scroll view, so the price is always in sight of the button.
            if let approved {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    files(approved)
                    pod(quote)
                }
            }
            if let failure {
                Text(failure).foregroundStyle(InstantPrint.attentionText).textSelection(.enabled)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let quote {
                    Button(submitting ? "Checking…" : "Render 1 take") { submit(quote) }
                        .buttonStyle(PrintButtonStyle(kind: .primary))
                        .disabled(submitting || approved == nil || wordingIssue != nil || missing?.isEmpty != true)
                } else {
                    Button("Open Compute") { dismiss(); session.workspace = .compute }
                }
            }
        }
        .padding(22).frame(width: 640, height: 700)
        .environment(\.colorScheme, .light)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .task {
            do { approved = try project.ingredientsSheet(scene: scene, shot: shot, plan: plan) } catch {
                problem = StudioSession.describe(error)
            }
        }
        .task(id: Check(quote: quote, count: checks)) { await check(quote) }
    }

    private func sheet(_ approved: ShotReferenceSheet.Approved) -> some View {
        HStack(alignment: .top, spacing: 14) {
            if let url = ReferenceAssetPaths.confinedURL(
                relativePath: approved.imagePath, in: project.directory, requireExisting: true
            ), let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 330, maxHeight: 180)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityLabel("Approved reference sheet")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Approved sheet · \(String(approved.pixelWidth)) × \(String(approved.pixelHeight))").bold()
                ForEach(LTXIngredients.panelFacts(from: approved), id: \.order) { panel in
                    Text("\(panel.order + 1). \(panel.title) · \(panel.role.displayName) · \(panel.position)")
                }
            }
            .font(.callout)
        }
    }

    private func wording(_ approved: ShotReferenceSheet.Approved) -> some View {
        let description = Binding(get: { plan.ingredients?.description ?? "" }, set: { text in
            var saved = plan.ingredients ?? .init(sheetDigest: "", description: "")
            saved.sheetDigest = approved.imageDigest
            saved.description = text
            plan.ingredients = saved
        })
        let action = Binding(get: { plan.ingredients?.action ?? plan.shotText(for: shot) }, set: { text in
            var saved = plan.ingredients ?? .init(sheetDigest: approved.imageDigest, description: "")
            saved.action = text == plan.shotText(for: shot) ? nil : text
            plan.ingredients = saved
        })
        return VStack(alignment: .leading, spacing: 6) {
            Text("What the sheet shows").bold()
            TextField("Say who or what is in each panel, and where", text: description, axis: .vertical)
                .lineLimit(3 ... 6)
            Text("What happens in the shot").bold()
            TextField("Action", text: action, axis: .vertical).lineLimit(3 ... 6)
            if let wordingIssue {
                HStack {
                    Text(wordingIssue).font(.callout).foregroundStyle(InstantPrint.attentionText)
                    if let saved = plan.ingredients, saved.sheetDigest != approved.imageDigest {
                        Button("Description still fits") { plan.ingredients?.sheetDigest = approved.imageDigest }
                    }
                }
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var wordingIssue: String? {
        guard let approved else { return nil }
        do { _ = try plan.ingredientsPrompt(for: shot, sheet: approved) } catch {
            return StudioSession.describe(error)
        }
        return nil
    }

    private var backbone: LTXIngredientsRecipe.Backbone {
        plan.ingredients?.backbone ?? .bf16
    }

    /// Nil until the pod has answered.
    private var missing: [String]? {
        guard case let .checked(info) = readiness else { return nil }
        return LTXIngredients.missing(in: info, for: backbone)
    }

    private func files(_ approved: ShotReferenceSheet.Approved) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Model files", selection: Binding(get: { backbone }, set: { choice in
                var saved = plan.ingredients ?? .init(sheetDigest: approved.imageDigest, description: "")
                saved.backbone = choice
                plan.ingredients = saved
            })) {
                ForEach(LTXIngredientsRecipe.Backbone.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).fixedSize().bold()
            Text(backbone.note).font(.callout)
        }
    }

    @ViewBuilder private func pod(_ quote: ProductionOperationQuote?) -> some View {
        if let quote {
            if case let .failed(message) = readiness {
                Text(message).foregroundStyle(InstantPrint.attentionText)
            } else if let missing, missing.isEmpty {
                Text("This pod has every node and \(backbone.title) model file Ingredients needs.")
                ForEach([
                    LTXIngredientsRecipe.adapterFile, backbone.transformerFile, backbone.encoderFile,
                ], id: \.self) { Text($0).font(.caption.monospaced()).textSelection(.enabled) }
            } else if let missing {
                Text("This pod cannot render Ingredients with the \(backbone.title) files. It is missing:")
                    .foregroundStyle(InstantPrint.attentionText)
                ForEach(missing, id: \.self) { Text("• " + $0).font(.caption.monospaced()).textSelection(.enabled) }
            } else {
                Text("Checking the pod’s nodes and model files…")
            }
            if readiness != .checking, missing?.isEmpty != true { Button("Check again") { checks += 1 } }
            Text(priceBasis(quote)).font(.callout)
        } else {
            Text("Rent a render pod with LTX-2.5 in Compute, then come back here.")
            Text(unrentedPrice).font(.callout).foregroundStyle(.secondary)
        }
    }

    /// Finished Ingredients takes of this size and length on this same pod, or an honest "unmeasured".
    private func priceBasis(_ quote: ProductionOperationQuote) -> String {
        let canvas = try? ShotFrame(shot: shot, plan: plan).resolution()
        let intervals = takes.compactMap { take -> Double? in
            guard take.ingredients?.backbone == backbone, take.execution.state == .done,
                  take.execution.podID == quote.podID,
                  take.request.expectedFrameCount == shot.frameCount,
                  canvas != nil, ShotFrame.resolution(for: take.request) == canvas,
                  let start = take.execution.remoteStartedAt, let finish = take.execution.remoteFinishedAt
            else { return nil }
            return finish.timeIntervalSince(start)
        }
        return quote.description(
            estimate: .measured(intervals: intervals, rate: quote.hourlyRate), forTakes: true
        )
    }

    private func check(_ quote: ProductionOperationQuote?) async {
        guard quote != nil, let endpoint = session.compute.rental.renderLease?.endpoint else { return }
        readiness = .checking
        do {
            let info = try await CockpitComfyClient(baseURL: endpoint, session: transport).installedNodes()
            try Task.checkCancellation()
            readiness = .checked(info)
        } catch {
            if !Task.isCancelled { readiness = .failed(StudioSession.describe(error)) }
        }
    }

    private func submit(_ quote: ProductionOperationQuote) {
        guard let approved, session.flushShots() else { return }
        submitting = true
        failure = nil
        Task { @MainActor in
            defer { submitting = false }
            do {
                let take = try project.freezeLTXIngredientsTake(
                    scene: scene, shot: shot, plan: plan,
                    prompt: plan.ingredientsPrompt(for: shot, sheet: approved),
                    seed: plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max)), backbone: backbone
                )
                guard take.ingredients?.sheetDigest == approved.imageDigest else {
                    throw StudioError.message("The approved sheet changed. Close this and review it again.")
                }
                try await session.queueProductionOperation(
                    take, sceneID: scene.id, in: project, quote: quote, transport: transport
                )
                session.message = "Queued 1 Ingredients take for \(shot.name)."
                dismiss()
            } catch { failure = StudioSession.describe(error) }
        }
    }
}
