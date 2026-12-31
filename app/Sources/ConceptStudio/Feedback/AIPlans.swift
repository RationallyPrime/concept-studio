import Foundation

/// An AI subscription a person may already pay for, and whether it includes credit for an API key.
/// Every sentence was read on the lab's own page on `AIPlan.checked`. Change them together.
struct AIPlan: Identifiable {
    let id: String
    let name: String
    /// What the plan includes for Studio, or that it includes nothing.
    let included: String
    var conditions: String?
    /// The page where the included credit is claimed.
    var claim: (title: String, url: URL)?
    let inStudio: String
    let source: URL

    static let checked = "31 December 2026"

    private static func page(_ address: String) -> URL {
        URL(string: address)!
    }

    static let all: [AIPlan] = [
        AIPlan(
            id: "claude",
            name: "Claude Max or Ultra",
            included: "API credit each month: $100 with Max, $200 with Ultra.",
            conditions: "No card needed. New subscribers wait 7 days. You choose one Claude Console organisation "
                + "for the credit and can’t change it yourself. Unused credit ends with the billing cycle.",
            claim: ("Claim it at claude.ai", page("https://claude.ai/settings/billing")),
            inStudio: "Then add a key from that organisation as your Anthropic key. A separate workspace with "
                + "its own spending limit keeps Studio’s share in view.",
            source: page("https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers")
        ),
        AIPlan(
            id: "claude-team",
            name: "Claude Team",
            included: "API credit each month: $20 for each Standard seat and $100 for each Premium seat, "
                + "up to $500 for the team.",
            conditions: "An owner claims it for one Claude Console organisation. The team waits 7 days first.",
            claim: ("Claim it at claude.ai", page("https://claude.ai/admin-settings/billing")),
            inStudio: "Then add a key from that organisation as your Anthropic key.",
            source: page("https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers")
        ),
        AIPlan(
            id: "claude-pro",
            name: "Claude Pro",
            included: "No API credit.",
            inStudio: "Claude in Studio needs a paid API key.",
            source: page("https://platform.claude.com/docs/en/about-claude/api-credits-for-subscribers")
        ),
        AIPlan(
            id: "chatgpt-pro",
            name: "ChatGPT Pro or Business",
            included: "API credit each month: $100, $200 or $500 with Pro. With Business, $20 or $100 for each "
                + "paid seat, up to $500.",
            conditions: "Your subscription must be 7 days old, and you must own both it and the API "
                + "organisation, under one email address. OpenAI says it also depends on your country and group. "
                + "Unused credit ends with the billing cycle.",
            claim: ("Claim it at chatgpt.com", page("https://chatgpt.com/settings/billing")),
            inStudio: "Then add a key from that organisation as your OpenAI key. You can also use the plan "
                + "itself with Continue with ChatGPT.",
            source: page("https://developers.openai.com/api/docs/guides/chatgpt-api-credits")
        ),
        AIPlan(
            id: "chatgpt-plus",
            name: "ChatGPT Plus",
            included: "No API credit.",
            inStudio: "Studio can use the plan itself for writing: choose Continue with ChatGPT.",
            source: page(
                "https://help.openai.com/en/articles/20001626-api-credits-benefit-for-eligible-chatgpt-subscriptions"
            )
        ),
        AIPlan(
            id: "google-pro",
            name: "Google AI Pro",
            included: "$10 of Google Cloud credit each month.",
            conditions: googleConditions,
            claim: ("Claim it in AI Studio", page(googleClaim)),
            inStudio: "Then add a key from that billing account as your Gemini key.",
            source: page("https://aistudio.google.com/docs/google-ai-plans")
        ),
        AIPlan(
            id: "google-ultra",
            name: "Google AI Ultra",
            included: "Google Cloud credit each month: $40 with Ultra 5x, $100 with Ultra 20x.",
            conditions: googleConditions,
            claim: ("Claim it in AI Studio", page(googleClaim)),
            inStudio: "Then add a key from that billing account as your Gemini key.",
            source: page("https://aistudio.google.com/docs/google-ai-plans")
        ),
        AIPlan(
            id: "grok",
            name: "A Grok plan",
            included: "No API credit. Paid plans can use the API, but it is billed separately.",
            inStudio: "Grok in Studio needs a key that is paid for.",
            source: page("https://grok.com/pricing")
        ),
        AIPlan(
            id: "muse",
            name: "A Muse Code plan",
            included: "No API credit. The plan works only inside Muse Code.",
            inStudio: "Muse in Studio needs a key that is paid for as you go.",
            source: page("https://dev.meta.ai/help/subscriptions/what-is-a-muse-code-subscription")
        ),
    ]

    private static let googleClaim = "https://aistudio.google.com/prompts/new_chat?dialog=gdp-claim-credits"
    private static let googleConditions = "Only the person who pays for the plan, on a personal Gmail address. "
        + "A new billing account needs a deposit first, usually $5, and the credit is used only while that "
        + "balance is above zero. Each month’s credit lasts 12 months."
}

/// Which plans the person said they pay for, kept as their ids. No value means not asked yet; an empty one
/// means none. It only decides what Studio shows: it never chooses a provider, a model or who pays for a job.
enum AIPlanAnswer {
    static let key = "ConceptStudio.aiPlans"
}
