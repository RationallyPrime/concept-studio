import SwiftUI

struct ComputeJobsView: View {
    let session: StudioSession
    var folder: URL?
    @State private var filter = Filter.all
    @State private var selection: UUID?
    @State private var reviewingCosts = false

    private enum Filter: String, CaseIterable {
        case all = "All"
        case rendering = "Rendering"
        case training = "Training"

        func includes(_ job: ComputeJob) -> Bool {
            switch self {
            case .all: true
            case .rendering: job.kind == .render
            case .training: job.kind == .training
            }
        }
    }

    private var rows: [ComputeJob] {
        if let folder {
            return session.compute.jobs.trainingJobs(in: folder, selectedRun: session.gpu.selectedHistoryRunID)
        }
        return session.compute.jobs.records.filter(filter.includes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Jobs").font(.headline).accessibilityAddTraits(.isHeader)
                Text(folder?.lastPathComponent ?? "Every project").font(.callout)
                    .foregroundStyle(StudioStyle.supportingText)
                Spacer()
                if folder == nil, let project = session.production {
                    Button("Production costs…") { reviewingCosts = true }
                        .sheet(isPresented: $reviewingCosts) {
                            ProductionSpendView(project: project, jobs: session.compute.jobs.records)
                        }
                }
                if folder == nil {
                    HStack(spacing: 0) {
                        ForEach(Filter.allCases, id: \.self) { group in
                            Button("\(group.rawValue) \(session.compute.jobs.records.count(where: group.includes))") {
                                filter = group
                            }.buttonStyle(InkSegmentStyle(selected: filter == group))
                        }
                    }.padding(2).background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("Show jobs")
                }
            }
            if rows.isEmpty {
                Text(folder == nil ? "No jobs in this view." : "No Compute receipt for the selected run.")
                    .foregroundStyle(StudioStyle.supportingText)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                    GridRow {
                        Text("Job").frame(maxWidth: .infinity, alignment: .leading)
                        Text("For").frame(maxWidth: .infinity, alignment: .leading)
                        Text("State")
                        Text("Time")
                        Text("Cost")
                    }.font(.caption).foregroundStyle(StudioStyle.supportingText)
                    ForEach(rows) { job in
                        Divider()
                        GridRow {
                            Button(job.title) { selection = selection == job.id ? nil : job.id }
                                .buttonStyle(.plain).fontWeight(.semibold)
                                .underline(selection == job.id)
                                .accessibilityLabel("Show details for \(job.title), \(job.originName)")
                                .accessibilityAddTraits(selection == job.id ? .isSelected : [])
                            Text(job.originName).lineLimit(1).help(job.originPath)
                            VStack(alignment: .leading, spacing: 3) {
                                PrintStateChip(state: .other(job.state.label))
                                if let reason = job.preparationFailure ?? (job.state == .failed ? job.detail : nil),
                                   !reason.isEmpty {
                                    Text(reason).font(.caption).lineLimit(2).help(reason)
                                        .foregroundStyle(InstantPrint.attentionText).padding(3)
                                        .background(InstantPrint.attention, in: RoundedRectangle(cornerRadius: 3))
                                }
                            }
                            Text(duration(job))
                            Text(job.cost.map(StudioMoney.format) ?? (job.finishedAt == nil ? "—" : "Unknown"))
                        }.font(.callout).monospacedDigit()
                    }
                }
                if let job = rows.first(where: { $0.id == selection }) { jobDetails(job) }
            }
        }
    }

    private func jobDetails(_ job: ComputeJob) -> some View {
        PrintPanel(padding: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(job.originPath).textSelection(.enabled)
                if let remote = job.remoteID { LabeledContent("Remote job", value: remote).textSelection(.enabled) }
                if let pod = job.podID { LabeledContent("Pod ID", value: pod).textSelection(.enabled) }
                if let url = job.externalEndpoint {
                    LabeledContent(
                        url.host == "api.runpod.ai" ? "RunPod queue" : "External Comfy connection",
                        value: url.absoluteString
                    ).textSelection(.enabled)
                }
                if job.externalEndpoint?.host == "api.runpod.ai" {
                    Text("Estimated execution cost. " + ComputePresentation.serverlessExtras)
                }
                if let limit = job.ceiling { LabeledContent("Approved ceiling", value: StudioMoney.format(limit)) }
                if !job.detail.isEmpty { Text(job.detail).textSelection(.enabled) }
                if job.state.occupiesGPU || job.state == .retained {
                    Button(job.state == .retained ? "Collect" : "Check job") { session.checkComputeJob(job) }
                        .disabled(session.busy)
                }
                if job.canRequestHubStop {
                    HubStopButton(session: session, jobID: job.id)
                } else if job.stopRequested == true, job.state.occupiesGPU {
                    Text("Stop requested. Waiting for confirmation.")
                }
                if let reason = job.preparationFailure { Text(reason).textSelection(.enabled) }
                if job.state == .waiting {
                    if job.needsRenderReview {
                        Text(ComputeJob.reviewRenderAgain).font(.caption)
                    } else {
                        Button("Run job") { session.runWaitingComputeJob(job) }
                            .disabled(!session.canStartWaitingJob(job) || session.compute.isStarting)
                    }
                    Button("Remove from queue") {
                        do { try session.compute.jobs.cancelWaiting(job.id) } catch {
                            session.errorMessage = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

    private func duration(_ job: ComputeJob) -> String {
        guard let start = job.startedAt else { return "—" }
        let seconds = max(0, Int((job.finishedAt ?? .now).timeIntervalSince(start)))
        return seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min"
    }
}

struct HubStopButton: View {
    let session: StudioSession
    let jobID: UUID
    @State private var requesting = false

    var body: some View {
        Button("Request stop") {
            requesting = true
            Task {
                defer { requesting = false }
                do { try await session.requestHubStop(jobID) } catch {
                    session.errorMessage = StudioSession.describe(error)
                }
            }
        }.disabled(requesting)
    }
}
