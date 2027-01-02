import SwiftUI

/// At the top of the window: a request that waits for an answer, or what the approved budgets have left.
struct AgentBudgetsButton: View {
    let session: StudioSession

    var body: some View {
        let waiting = session.agentBudgets.waiting
        if let request = waiting.first {
            Button { session.agentBudgets.isPresented = true } label: {
                Text(waiting.count == 1 ? "An AI app asks for \(StudioMoney.format(request.amount))"
                    : "AI apps ask for \(waiting.count) budgets")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(InstantPrint.developerButton, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain).fixedSize()
            .help("Read the request, then approve or decline it")
        } else if let left = session.agentBudgets.left {
            Button("AI app budget · \(StudioMoney.format(left)) left") { session.agentBudgets.isPresented = true }
                .buttonStyle(.plain).font(.system(size: 13)).monospacedDigit()
                .foregroundStyle(InstantPrint.frameItem).fixedSize()
                .help("See what AI apps have spent, or end a budget")
        }
    }
}

struct AgentBudgetsPresenter: ViewModifier {
    @Bindable var budgets: AgentBudgets

    func body(content: Content) -> some View {
        content.sheet(isPresented: $budgets.isPresented) { AgentBudgetsSheet(budgets: budgets) }
    }
}

struct AgentBudgetsSheet: View {
    let budgets: AgentBudgets
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?
    /// The rows on screen, in their order since the sheet opened.
    @State private var shown: [UUID] = []

    var body: some View {
        let rows = budgets.listed(after: shown)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Budgets for AI apps").font(.title2)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            // One height whatever it holds: a sheet that grew would move its buttons while someone clicks.
            VStack(alignment: .leading, spacing: 14) {
                if rows.isEmpty { explanation } else { list(rows) }
                if let problem = failure ?? budgets.problem {
                    StudioNotice(problem, symbol: "exclamationmark.triangle")
                }
            }
            .frame(height: 460, alignment: .top)
            Text("These are estimates. RunPod bills each queue by the hour, not each job, and starting a GPU and "
                + "its idle time before it stops cost extra. Jobs you start yourself never use a budget.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(24).frame(width: 560)
        .onChange(of: budgets.all, initial: true) { shown = budgets.listed(after: shown).map(\.id) }
    }

    private var explanation: some View {
        Text("An AI app you connect to Studio can ask for an amount to spend on one task in the open film. "
            + "The request appears here, and nothing is spent until you approve it.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func list(_ rows: [AgentBudget]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(rows) { budget in
                    AgentBudgetRow(budget: budget, attempt: attempt, budgets: budgets)
                    if budget.id != rows.last?.id { Divider() }
                }
            }
        }
    }

    private func attempt(_ action: () throws -> Void) {
        do {
            try action()
            failure = nil
        } catch { failure = StudioSession.describe(error) }
    }
}

private struct AgentBudgetRow: View {
    let budget: AgentBudget
    let attempt: (() throws -> Void) -> Void
    let budgets: AgentBudgets

    private var amount: String {
        StudioMoney.format(budget.amount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(budget.filmName).font(.headline)
                Spacer()
                Text(budget.asked.formatted(.relative(presentation: .named))).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(budget.app.map { "Written by an app that calls itself “\($0)”:" } ?? "Written by the AI app:")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                // However long its text is, the amount and the buttons stay in view.
                ViewThatFits(in: .vertical) {
                    words
                    ScrollView { words }
                }
                .frame(maxHeight: 120)
                .padding(10).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            switch budget.state {
            case .waiting: request
            case .declined: Text("Declined").font(.title3.weight(.semibold))
            default: account
            }
        }
    }

    private var words: some View {
        Text(verbatim: budget.task).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }

    private var request: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("It asks to spend up to \(amount).").font(.title3.weight(.semibold))
            Text("Before each job Studio holds back the most it could cost, and refuses it when that no longer fits. "
                + "Retries come out of the same \(amount). RefPacks a job needs that exist only on this Mac go to "
                + "your private Hugging Face dataset first. What a language model charges for writing a prompt or a "
                + "take’s name is not counted. You can end the budget at any time.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                // No keyboard shortcut: only a click on the amount itself approves it.
                Button("Decline") { attempt { try budgets.decline(budget.id) } }
                Button("Approve \(amount)") { attempt { try budgets.approve(budget.id) } }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
            }
        }
    }

    private var account: some View {
        VStack(alignment: .leading, spacing: 10) {
            balance
            jobs
        }
        .monospacedDigit()
    }

    /// One height however many there are, so a job that starts doesn't move the rows below.
    private var jobs: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if budget.spending.isEmpty { Text("No jobs yet.").foregroundStyle(.secondary) }
                ForEach(budget.spending.reversed()) { job in
                    HStack(alignment: .firstTextBaseline) {
                        Text(job.title).lineLimit(1)
                        Spacer()
                        Text(job.cost.map { "About " + StudioMoney.format($0) }
                            ?? "Up to \(StudioMoney.format(job.most))").foregroundStyle(.secondary)
                    }
                    if let problem = job.problem {
                        Text(problem).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 84)
    }

    private var balance: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(budget.state == .ended ? "Ended"
                    : "\(StudioMoney.format(max(0, budget.left))) left of \(amount)").font(.title3.weight(.semibold))
                Text("Spent about \(StudioMoney.format(budget.spent))"
                    + (budget.held > 0 ? " · \(StudioMoney.format(budget.held)) held back for jobs" : ""))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                // Always there, so a job that starts or ends doesn't move the rows below.
                Text("Ending the budget starts no more jobs. To stop one that runs, use Compute.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if budget.state == .approved {
                Button("End budget") { attempt { try budgets.end(budget.id) } }
            }
        }
    }
}
