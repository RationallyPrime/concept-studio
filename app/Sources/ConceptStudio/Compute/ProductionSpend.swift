import Foundation
import SwiftUI

/// A read-only snapshot. RunPod execution time and local lease deltas are estimates, never invoiced charges.
struct ProductionSpend {
    struct Line: Identifiable {
        let id: UUID
        let scene: String
        let shot: String
        let title: String
        let operation: String
        let state: ComputeJob.State
        let date: Date
        let provider: String?
        let remoteID: String?
        var estimate: Double?
        var chosen: Bool

        var identity: String {
            guard let provider, let remoteID, !remoteID.isEmpty else { return id.uuidString }
            return provider + "/" + remoteID
        }
    }

    private(set) var lines: [Line] = []
    private(set) var incomplete = false

    var known: Double? {
        let amounts = lines.compactMap(\.estimate)
        return amounts.isEmpty ? nil : amounts.reduce(0, +)
    }

    var perChoice: Double? {
        let count = lines.count(where: \.chosen)
        guard count > 0, !incomplete, lines.allSatisfy({ $0.estimate != nil }) else { return nil }
        return known.map { $0 / Double(count) }
    }

    init(_ project: ProductionProject, jobs: [ComputeJob]) {
        let folder = project.directory.standardizedFileURL.path
        var remaining = Dictionary(jobs.filter {
            $0.originPath == folder && $0.request?.productionScene != nil
        }.map { ($0.id, $0) }, uniquingKeysWith: { old, new in old.cost == nil ? new : old })
        incomplete = !project.brokenScenes.isEmpty
        for scene in project.scenes {
            let choices = try? project.edit(for: scene.id).chosenTakeByShot
            if choices == nil { incomplete = true }
            let finishes = try? project.finishRecords(sceneID: scene.id)
            if finishes == nil { incomplete = true }
            for shot in scene.shots {
                let read = try? project.readableTakes(sceneID: scene.id, shotID: shot.id)
                if read?.unreadable != 0 { incomplete = true }
                let records = (read?.takes ?? []) + (finishes ?? []).filter { $0.shotID == shot.id }
                for take in records {
                    let job = remaining.removeValue(forKey: take.jobID)
                    let chosen = choices?[shot.id] == take.id.uuidString && take.completedMovie != nil
                    add(take, scene: scene.id, title: scene.name + " · " + shot.name, chosen: chosen, job: job)
                }
            }
        }
        // A failed or interrupted attempt can survive in Compute even if its scene no longer opens.
        var recovered: [Line] = []
        for job in remaining.values.sorted(by: { $0.enqueuedAt > $1.enqueuedAt }) {
            guard let request = job.request, let scene = request.productionScene else { continue }
            if let take = try? request.productionAttempt(job.id, in: project) {
                add(take, scene: scene, title: take.shotID, chosen: false, job: job)
                continue
            }
            guard job.state != .waiting && job.state != .planned || job.cost != nil else { continue }
            let shot: String
            switch request {
            case let .productionTake(_, id), let .productionFinish(_, id): shot = id
            default: continue
            }
            let title = project.scenes.first { $0.id == scene }.flatMap { scene in
                scene.shots.first { $0.id == shot }.map { scene.name + " · " + $0.name }
            }
            recovered.append(Line(
                id: job.id, scene: scene, shot: shot, title: title ?? shot,
                operation: job.operationTitle ?? "Recovered attempt",
                state: job.state, date: job.enqueuedAt, provider: job.podID ?? job.externalEndpoint?.absoluteString,
                remoteID: job.remoteID, estimate: job.cost, chosen: false
            ))
        }
        // Receipts own the final amount and identity even when an older queue row survived recovery.
        lines += recovered
        consolidate()
    }

    private mutating func add(_ take: TakeRecord, scene: String, title: String, chosen: Bool, job: ComputeJob?) {
        let run = take.execution
        let state = job?.state ?? run.state
        guard state != .waiting && state != .planned || take.cost.gpuCost != nil || job?.cost != nil else { return }
        let operation: String = if let finish = take.finish {
            finish.title
        } else if let repair = take.repair {
            repair.title
        } else if let promotion = take.pixelPromotion {
            promotion.title
        } else if take.isRefinement || take.recomposition != nil {
            take.displayRecipe
        } else {
            take.origin == "replay" || take.parentTakeID != nil ? "Retry" : "Take"
        }
        let provider = run.podID ?? job?.podID ?? run.server?.absoluteString ?? job?.externalEndpoint?.absoluteString
        lines.append(Line(
            id: run.attemptID, scene: scene, shot: take.shotID, title: title, operation: operation, state: state,
            date: run.queuedAt, provider: provider, remoteID: run.promptID ?? job?.remoteID,
            estimate: take.cost.currency == "USD" ? take.cost.gpuCost ?? job?.cost : nil, chosen: chosen
        ))
    }

    private mutating func consolidate() {
        var byID: [String: Line] = [:]
        for var line in lines {
            if let amount = line.estimate, !amount.isFinite || amount < 0 { line.estimate = nil }
            if var prior = byID[line.identity] {
                prior.chosen = prior.chosen || line.chosen
                prior.estimate = prior.estimate ?? line.estimate
                byID[line.identity] = prior
            } else {
                byID[line.identity] = line
            }
        }
        lines = byID.values.sorted { ($0.title, $0.date, $0.id.uuidString) < ($1.title, $1.date, $1.id.uuidString) }
    }
}

struct ProductionSpendView: View {
    let project: ProductionProject
    let jobs: [ComputeJob]
    @Environment(\.dismiss) private var dismiss
    @State private var report: ProductionSpend?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(project.name + " · Render costs").font(.title2)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let report {
                HStack {
                    Text("Known estimates  " + (report.known.map(StudioMoney.format) ?? "—")).bold()
                    Spacer()
                    if let unit = report.perChoice {
                        Text(StudioMoney.format(unit) + " per chosen take")
                    }
                }
                Text("These estimates use execution time or observed rental spend. Check your provider for "
                    + "confirmed charges. Unattributed startup, idle and storage costs are excluded.")
                    .font(.callout).foregroundStyle(.secondary)
                if report.incomplete { Text("Some production receipts or scene files could not be read.") }
                if report.lines.isEmpty { Text("No render attempts recorded yet.") }
                List {
                    let groups = Dictionary(grouping: report.lines) { $0.scene + "/" + $0.shot }
                    ForEach(groups.keys.sorted(), id: \.self) { key in
                        let rows = groups[key] ?? []
                        Section {
                            ForEach(rows) { row in
                                HStack {
                                    Text(row.operation)
                                    if row.chosen { Text("Chosen").bold() }
                                    Text(row.state.label).foregroundStyle(.secondary)
                                    Spacer()
                                    Text(String(row.id.uuidString.prefix(8))).font(.caption.monospaced())
                                    Text(row.estimate.map(StudioMoney.format) ?? "Unknown").monospacedDigit()
                                        .frame(width: 95, alignment: .trailing)
                                }
                            }
                        } header: {
                            let known = rows.compactMap(\.estimate)
                            HStack {
                                Text(rows.first?.title ?? key)
                                Spacer()
                                Text(known.isEmpty ? "—" : StudioMoney.format(known.reduce(0, +)))
                            }
                        }
                    }
                }
            } else { ProgressView() }
        }
        .padding(22).frame(width: 660, height: 500)
        .task { report = ProductionSpend(project, jobs: jobs) }
    }
}
