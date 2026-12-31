import SwiftUI

/// Asks which AI plans the person already pays for, and opens the page where included credit is claimed.
struct AIPlansView: View {
    private let answered: (Bool) -> Void
    @AppStorage private var stored: String?

    init(preferences: UserDefaults, answered: @escaping (Bool) -> Void = { _ in }) {
        _stored = AppStorage(AIPlanAnswer.key, store: preferences)
        self.answered = answered
    }

    private var chosen: Set<String>? {
        stored.map { Set($0.split(separator: ",").map(String.init)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Some plans include credit for an API key. Claim that before you pay for a key.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2)) {
                ForEach(AIPlan.all) { plan in
                    Toggle(plan.name, isOn: Binding(
                        get: { chosen?.contains(plan.id) == true },
                        set: { on in
                            var plans = chosen ?? []
                            if on { plans.insert(plan.id) } else { plans.remove(plan.id) }
                            stored = plans.sorted().joined(separator: ",")
                        }
                    )).toggleStyle(.checkbox)
                }
                Toggle("None of these", isOn: Binding(
                    get: { stored == "" }, set: { stored = $0 ? "" : nil }
                )).toggleStyle(.checkbox)
            }
            ForEach(AIPlan.all.filter { chosen?.contains($0.id) == true }) { card($0) }
            Text("Checked on \(AIPlan.checked) on each lab’s own pages. Studio changes nothing in your accounts. "
                + "None of this pays for rendering.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: stored, initial: true) { answered(stored != nil) }
    }

    private func card(_ plan: AIPlan) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(plan.name).font(.callout.weight(.semibold))
            ForEach([plan.included, plan.conditions, plan.inStudio].compactMap(\.self), id: \.self) {
                Text($0).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                if let claim = plan.claim { Link(claim.title, destination: claim.url) }
                Link("Where this comes from", destination: plan.source)
                    .accessibilityLabel("Where this comes from, \(plan.name)")
            }.font(.callout)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// The same question, folded away until someone opens it.
struct AIPlansDisclosure: View {
    let preferences: UserDefaults
    @State private var open = false

    var body: some View {
        DisclosureGroup("Do you already pay for an AI plan?", isExpanded: $open) {
            AIPlansView(preferences: preferences).padding(.top, 8)
        }
    }
}
