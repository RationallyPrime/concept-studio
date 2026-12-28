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
    @State private var presenting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button("Render with Ingredients…") { presenting = true }
            Text("Experimental. Uses this shot’s approved reference sheet. Nothing renders until you review it.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $presenting) {
            LTXIngredientsSheet(
                session: session, project: project, scene: scene, shot: shot, plan: $plan
            )
        }
    }
}

/// Confirm the approved sheet and the exact backbone before reviewing the transfer and price.
struct LTXIngredientsSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    @Binding var plan: ShotPlan
    @Environment(\.dismiss) private var dismiss
    @State private var approved: ShotReferenceSheet.Approved?
    @State private var problem: String?

    var body: some View {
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
            if let approved {
                Divider()
                files(approved)
                Link("Review Ingredients adapter access", destination: URL(
                    string: "https://huggingface.co/" + LTXIngredientsRecipe.adapterRepo
                )!)
            }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                ServerlessPostButton(
                    session: session, project: project, sceneID: scene.id, freeze: freeze,
                    collected: { _ in dismiss() }, title: "Review Ingredients on RunPod…"
                )
                .buttonStyle(PrintButtonStyle(kind: .primary))
                .disabled(approved == nil || wordingIssue != nil)
            }
        }
        .padding(22).frame(width: 640, height: 680)
        .environment(\.colorScheme, .light)
        .task {
            do { approved = try project.ingredientsSheet(scene: scene, shot: shot, plan: plan) } catch {
                problem = StudioSession.describe(error)
            }
        }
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

    private func freeze() throws -> TakeRecord {
        guard let approved, session.flushShots() else {
            throw StudioError.message("Save the shot and review its approved sheet again.")
        }
        let take = try project.freezeLTXIngredientsTake(
            scene: scene, shot: shot, plan: plan, prompt: plan.ingredientsPrompt(for: shot, sheet: approved),
            seed: plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max)), backbone: backbone
        )
        guard take.ingredients?.sheetID == approved.id, take.ingredients?.sheetDigest == approved.imageDigest else {
            throw StudioError.message("The approved sheet changed. Close this and review it again.")
        }
        return take
    }
}
