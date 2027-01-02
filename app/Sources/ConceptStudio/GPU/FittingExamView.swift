import AppKit
import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

/// End-to-end blind fitting exam sheet for a saved pruned Ref2VA fitting adapter (`KRA-1594 · F51`).
/// Starts cleanly from the empty state: plans exams with verified training evidence, reviews and
/// quotes matched off/on Ref2VA requests on RunPod Serverless, retains partial progress,
/// enforces media-before-scoring and identical-output inconclusive guards, records separate blind
/// criteria, and displays held-out vs seen tallies without ever auto-running or auto-publishing.
struct FittingExamSheet: View {
    @State private var model: FittingExamModel
    @Environment(\.dismiss) private var dismiss

    init(session: StudioSession, run: TrainingRun, checkpointPath: String, projectFolder: URL) {
        _model = State(initialValue: FittingExamModel(
            session: session, run: run, checkpointPath: checkpointPath, projectFolder: projectFolder
        ))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blind fitting exam").font(.title2.bold())
                    Text("\(model.run.runID) · \(model.checkpointPath)")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            StudioNotice(FittingExam.limitsNotice, symbol: "info.circle")
            if let error = model.errorMessage { FailureNotice(error) }
            if let status = model.statusMessage {
                Text(status).font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    planSection
                    Divider()
                    savedExamsSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(22)
        .frame(width: 820, height: 680)
        .instantPrintGround()
        .task {
            if model.session.gpu.provider == nil { model.session.configureGPU() }
            model.load()
        }
        .sheet(item: $model.activeReview) { review in
            FittingExamPairReviewSheet(review: review, model: model) {
                model.activeReview = nil
            }
        }
    }

    private var planSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Plan a blind fitting exam").font(.headline)
            if let evidence = model.trainingEvidence {
                Text(
                    "Verified training set (\(evidence.trainingRole.displayName) · \(evidence.trainingPairCount) "
                        + "pair(s) · \(evidence.inputDigest.prefix(12))…). Role is locked to training."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                if !evidence.seenPeople.isEmpty || !evidence.seenThings.isEmpty {
                    Text(
                        "Guarded seen training identities: "
                            + "\(evidence.seenPeople.sorted().joined(separator: ", ")) · "
                            + "\(model.kind.secondaryRole.displayName.lowercased())s: "
                            + "\(evidence.seenThings.sorted().joined(separator: ", "))"
                    )
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                }
            } else if let issue = model.trainingEvidenceError {
                StudioNotice(issue, symbol: "exclamationmark.triangle")
            }
            Form {
                TextField("Additional seen training people (comma separated)", text: $model.extraSeenPeopleText)
                TextField(
                    "Additional seen training \(model.kind.secondaryRole.displayName.lowercased())s (comma separated)",
                    text: $model.extraSeenThingsText
                )
                TextField("Matched seeds (comma separated)", text: $model.seedText)
                Picker("Clip length (24 fps)", selection: $model.frames) {
                    ForEach(FittingExam.defaultFrameChoices, id: \.self) { count in
                        Text("\(count) frames").tag(count)
                    }
                }
                HStack {
                    Text("Adapter strength")
                    Slider(value: $model.adapterStrength, in: 0.2 ... 1.5, step: 0.05)
                    Text(String(format: "%.2f", model.adapterStrength)).monospacedDigit()
                }
            }.formStyle(.columns)
            ForEach($model.drafts) { $draft in
                draftRow($draft)
            }
            HStack(spacing: 10) {
                Button("Add pair", systemImage: "plus") { model.addDraft() }
                Spacer()
                Text("\(model.plannedBillableTakes) Ref2VA control takes · nothing renders automatically")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                Button("Freeze blind exam plan") { _ = model.freezeExam() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(!model.canPlan)
            }
        }
    }

    private func draftRow(_ draft: Binding<FittingExamModel.CaseDraft>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle("Held-out (unseen)", isOn: draft.isHeldOut)
                Spacer()
                if model.drafts.count > 1 {
                    Button("Remove") { model.removeDraft(id: draft.wrappedValue.id) }.controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                TextField("Customer name", text: draft.customer)
                if model.kind == .outfit { TextField("Catalogue wearer", text: draft.wearer) }
                TextField(model.kind == .outfit ? "Outfit name" : "Prop name", text: draft.thing)
                TextField("Pose", text: draft.pose)
            }
            TextField("Reviewed Ref2VA prompt", text: draft.prompt, axis: .vertical).lineLimit(2 ... 3)
            HStack(spacing: 8) {
                Button(draft.wrappedValue.personPhoto?.lastPathComponent ?? "Person · Picture 1…") {
                    if let url = chooseFile(imagesOnly: true) { draft.wrappedValue.personPhoto = url }
                }.controlSize(.small)
                Button(
                    draft.wrappedValue.referencePhoto?.lastPathComponent
                        ?? "\(model.kind.secondaryRole.displayName) · Picture 2…"
                ) {
                    if let url = chooseFile(imagesOnly: true) { draft.wrappedValue.referencePhoto = url }
                }.controlSize(.small)
                Button(draft.wrappedValue.targetPhoto?.lastPathComponent ?? "Optional real target (judging only)…") {
                    if let url = chooseFile(imagesOnly: true) { draft.wrappedValue.targetPhoto = url }
                }.controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder private var savedExamsSection: some View {
        Text("Saved blind exams").font(.headline)
        if model.exams.isEmpty {
            Text(
                "No saved fitting exam yet for this run. Freeze a plan above to quote and run matched off/on "
                    + "Ref2VA pairs or reopen partial progress here."
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        } else {
            Picker("Exam", selection: $model.selectedID) {
                ForEach(model.exams.reversed()) { item in
                    Text("\(item.kind.displayName) · \(item.billableTakeCount) takes · \(item.examDigest.prefix(8))")
                        .tag(Optional(item.id))
                }
            }
            .onChange(of: model.selectedID) { model.syncSelection() }
            if let exam = model.selectedExam { examDetail(exam) }
        }
    }

    private func examDetail(_ exam: FittingExam) -> some View {
        let sheet = exam.blindSheet()
        return VStack(alignment: .leading, spacing: 12) {
            Text(exam.billableSummary).font(.callout)
            Text("Reference order: \(exam.referenceOrder.joined(separator: " → ")) · Targets stay human-judging only.")
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
            Text(FittingExam.routeLimitsNotice).font(.caption).foregroundStyle(StudioStyle.supportingText)
            if !model.evidenceStatus.isComplete {
                StudioNotice(
                    "Inconclusive until complete: " + model.evidenceStatus.reasons.joined(separator: " "),
                    symbol: "exclamationmark.triangle"
                )
            }
            ForEach(sheet.pairs) { pair in
                pairCard(pair, exam: exam)
                Divider()
            }
            HStack(spacing: 12) {
                Button("Reveal and tally") { model.revealExam() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(
                        model.mutating || !model.evidenceStatus.isComplete
                            || exam.pairChoices.count < sheet.pairs.count
                    )
                Button("Export fitting_exam.py JSON…") {
                    if let folder = chooseFolder() { model.exportBundle(to: folder) }
                }
                .disabled(model.mutating)
            }
            if let report = model.report { reportSummary(report) }
            if let revealed = model.revealed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Revealed pairs").font(.subheadline.bold())
                    ForEach(revealed) { item in
                        let bucket = item.isHeldOut ? "Held-out" : "Trained"
                        Text(
                            "#\(item.pair) [\(bucket)] \(item.customer) · \(item.thing) · "
                                + "\(item.leftCode)=\(item.leftArm.rawValue), "
                                + "\(item.rightCode)=\(item.rightArm.rawValue)"
                        )
                        .font(.caption.monospaced())
                    }
                }
            }
        }
    }

    private func pairCard(_ pair: FittingExam.BlindPair, exam: FittingExam) -> some View {
        let currentChoice = exam.pairChoices.first { $0.left == pair.left && $0.right == pair.right }
        let bothReady = exam.pairHasVerifiedOutputs(pair, in: model.projectFolder)
        let identical = exam.pairHasIdenticalOutputs(pair, in: model.projectFolder)
        let pendingGPU = exam.pairHasPendingSubmission(pair, in: model.projectFolder)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Pair \(pair.pair)").font(.subheadline.bold())
                Spacer()
                if exam.revealedAt == nil {
                    Button("Review & quote Ref2VA pair…") { Task { await model.openPairReview(pair: pair.pair) } }
                        .controlSize(.small)
                        .disabled(model.mutating || pendingGPU || bothReady || model.session.busy
                            || model.session.demoMode)
                }
            }
            if pendingGPU {
                StudioNotice(
                    "Pair \(pair.pair) has a pending or uncertain GPU submission. Recover it in Compute before "
                        + "queueing or attaching replacement outputs.",
                    symbol: "clock.badge.exclamationmark"
                )
            }
            if identical {
                StudioNotice(
                    "Both outputs are byte-identical (same SHA-256). Identical outputs are inconclusive and "
                        + "cannot choose a winner.",
                    symbol: "exclamationmark.triangle"
                )
            }
            HStack(alignment: .top, spacing: 12) {
                outputColumn(
                    code: pair.left, hasTarget: pair.judgingTargetPath != nil,
                    pendingGPU: pendingGPU, exam: exam
                )
                outputColumn(
                    code: pair.right, hasTarget: pair.judgingTargetPath != nil,
                    pendingGPU: pendingGPU, exam: exam
                )
                if let targetPath = pair.judgingTargetPath,
                   let targetURL = ReferenceAssetPaths.confinedURL(
                       relativePath: targetPath, in: model.projectFolder, requireExisting: true
                   ) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Real target (judging only)").font(.caption.bold())
                        PhotoView(url: targetURL, fill: false).frame(width: 170, height: 120)
                    }
                }
            }
            HStack(spacing: 8) {
                Button("Prefer \(pair.left)") { model.recordChoice(pair: pair, chosen: pair.left) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice?.chosen == pair.left))
                    .disabled(!bothReady || identical)
                Button("Prefer \(pair.right)") { model.recordChoice(pair: pair, chosen: pair.right) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice?.chosen == pair.right))
                    .disabled(!bothReady || identical)
                Button("Neither") { model.recordChoice(pair: pair, chosen: nil) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice != nil && currentChoice?.chosen == nil))
                    .disabled(!bothReady)
            }
            .disabled(exam.revealedAt != nil || model.mutating)
            if !bothReady {
                Text("Render or attach both outputs before choosing a preference; each verified output can be "
                    + "assessed independently without exposing order.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }

    private func outputColumn(
        code: String, hasTarget: Bool, pendingGPU: Bool, exam: FittingExam
    ) -> some View {
        let output = exam.take(forCode: code)?.recordedOutput
        let verified = exam.isOutputVerified(forCode: code, in: model.projectFolder)
        let mediaURL = output.flatMap {
            ReferenceAssetPaths.confinedURL(
                relativePath: $0.relativePath,
                in: model.projectFolder,
                requireExisting: true
            )
        }
        let isVideo = mediaURL.map { Sources.isVideo(Sources.suffix(of: $0.lastPathComponent)) } ?? false
        let assessment = exam.assessments.first { $0.code == code }
        return VStack(alignment: .leading, spacing: 6) {
            Text(code).font(.caption.monospaced().bold())
            if let output, let url = mediaURL, verified {
                if isVideo {
                    GeneratedVideo(url: url).id("\(code):\(output.sha256):\(output.relativePath)")
                        .frame(width: 220, height: 125)
                } else {
                    PhotoView(url: url, fill: false).id("\(code):\(output.sha256):\(output.relativePath)")
                        .frame(width: 220, height: 125)
                }
            } else {
                Text("Not rendered or attached")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    .frame(width: 220, height: 125).border(Color(nsColor: .separatorColor))
            }
            Button(output == nil ? "Attach output…" : "Replace output…") {
                if let file = chooseFile(imagesOnly: false) {
                    Task { await model.attachOutput(forCode: code, from: file) }
                }
            }
            .controlSize(.small)
            .disabled(exam.revealedAt != nil || model.mutating || pendingGPU)
            if verified, exam.revealedAt == nil {
                criteriaControls(code: code, hasTarget: hasTarget, isVideo: isVideo, assessment: assessment)
            }
        }
        .frame(width: 230, alignment: .leading)
    }

    private func criteriaControls(
        code: String, hasTarget: Bool, isVideo: Bool, assessment: FittingExam.TakeAssessment?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Reject reason (optional)", text: Binding(
                get: { assessment?.rejectedReason ?? "" },
                set: { model.setRejectedReason(code: code, reason: $0) }
            ))
            .font(.caption)
            if hasTarget {
                ForEach(FittingExam.Check.allCases, id: \.self) { check in
                    let disabled = check == .motion && !isVideo
                    HStack(spacing: 4) {
                        Text(check.label).font(.caption).frame(width: 62, alignment: .leading)
                        Button("Pass") { model.setCheck(code: code, check: check, passed: true) }
                            .buttonStyle(InkSegmentStyle(selected: assessment?.checks[check] == true))
                            .controlSize(.mini).disabled(disabled)
                        Button("Fail") { model.setCheck(code: code, check: check, passed: false) }
                            .buttonStyle(InkSegmentStyle(selected: assessment?.checks[check] == false))
                            .controlSize(.mini).disabled(disabled)
                    }
                }
            }
        }
    }

    private func reportSummary(_ report: FittingExam.TallyReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tally (\(report.pairsChosen)/\(report.pairsPlanned) pairs)").font(.headline)
            tallyLine("Held-out", group: report.heldOut)
            tallyLine("Trained (separate)", group: report.trained)
            Text(report.limits).font(.caption).foregroundStyle(StudioStyle.supportingText)
        }
    }

    private func tallyLine(_ label: String, group: FittingExam.GroupTally) -> some View {
        let checks = FittingExam.Check.allCases.compactMap { check -> String? in
            let on = group.checksOn[check], off = group.checksOff[check]
            guard (on?.total ?? 0) + (off?.total ?? 0) > 0 else { return nil }
            let onText = "\(on?.passed ?? 0)/\(on?.total ?? 0)"
            let offText = "\(off?.passed ?? 0)/\(off?.total ?? 0)"
            return "\(check.label) on \(onText) vs off \(offText)"
        }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            Text(
                "\(label): adapter on \(group.preferredOn), off \(group.preferredOff), "
                    + "neither \(group.neither) (rejected on \(group.rejectedOn), off \(group.rejectedOff))"
            )
            .font(.callout.monospacedDigit())
            if !checks.isEmpty {
                Text("Checks vs real target: \(checks)").font(.caption.monospacedDigit())
                    .foregroundStyle(StudioStyle.supportingText)
            }
        }
    }

    private func chooseFile(imagesOnly: Bool) -> URL? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = imagesOnly
            ? [.png, .jpeg, .webP]
            : [.image, .movie, .mpeg4Movie, .quickTimeMovie]
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }
}

private struct FittingExamPairReviewSheet: View {
    let review: FittingExam.PairRenderReview
    let model: FittingExamModel
    let onCancel: () -> Void
    private let route = ServerlessRenderRoute.ref2va

    private var privateInputs: Bool {
        review.quote?.destination != nil
    }

    var session: StudioSession {
        model.session
    }

    var activeJob: ComputeJob? {
        session.compute.jobs.records.first { job in
            guard case let .fittingExamPair(approval) = job.request else { return false }
            return job.state.occupiesGPU && approval.examID == review.examID && approval.pair == review.pair
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review & quote Ref2VA pair #\(review.pair)").font(.title2.bold())
            Text("Blind codes \(review.leftCode) and \(review.rightCode) stay hidden until reveal.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            GroupBox("Matched Ref2VA requests (off vs on)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Off arm: \(review.offRequestSummary)").font(.caption)
                    Text("On arm: \(review.onRequestSummary)").font(.caption)
                    Text("Target excluded from model inputs: \(review.targetExcludedFromModel ? "Yes" : "No")")
                        .font(.caption.bold())
                    Text("Prompt: \(review.prompt)").font(.caption).foregroundStyle(StudioStyle.supportingText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let quote = review.quote {
                let price = quote.price
                let count = review.pendingTakeCount
                let cost = StudioMoney.format(price.maximumExecutionCost * Double(count))
                Text(FittingExam.routeLimitsNotice)
                Text("\(StudioMoney.perHour(price.hourlyRate)) for \(count) take\(count == 1 ? "" : "s"), "
                    + "up to \(Int(price.seconds)) seconds each. Maximum execution charge \(cost). "
                    + ComputePresentation.serverlessExtras)
                if let target = quote.destination {
                    Text("Large inputs, including any required checkpoint or photos, stay in your private "
                        + "Hugging Face dataset \(target). Other files go directly to the worker.")
                } else {
                    Text("The pictures and any required checkpoint go straight to the worker.")
                }
                RenderAccounts(
                    session: session, operation: .take(publish: false, long: false, privateInputs: privateInputs),
                    route: route
                )
            }
            HStack {
                Button("Close", action: onCancel).keyboardShortcut(.cancelAction)
                Spacer()
                if model.mutating {
                    ProgressView(session.message).controlSize(.small)
                    if let job = activeJob, job.canRequestHubStop {
                        HubStopButton(session: session, jobID: job.id)
                    } else if activeJob?.stopRequested == true {
                        Text("Waiting for stop confirmation.")
                    }
                } else {
                    Button("Send and run") {
                        guard let token = session.checkedRenderToken(for: route, privateInputs: privateInputs)
                        else { return }
                        session.perform("Preparing the blind exam…", usesPod: false) {
                            await model.queueReviewedPair(review, token: token)
                        }
                    }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(session.busy || review.quote?.price.account != session.gpu.runpodKeyFingerprint
                        || session.checkedRenderToken(for: route, privateInputs: privateInputs) == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 560)
    }
}
