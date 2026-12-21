import Foundation

enum VoiceCastingAvailability: String, CaseIterable, Identifiable, Codable, Sendable {
    case enabled
    case advancedOnly
    case disabled

    static let preferenceKey = "ConceptStudio.voiceCastingAvailability"

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .enabled: "Enabled"
        case .advancedOnly: "Advanced only"
        case .disabled: "Disabled"
        }
    }

    var summary: String {
        switch self {
        case .enabled:
            "Show voice casting in Cast & World."
        case .advancedOnly:
            "Show voice casting in Cast & World only when Advanced user is turned on."
        case .disabled:
            "Hide voice casting across the app. Saved voices, recordings and approvals remain intact."
        }
    }

    func isVisible(advancedUser: Bool) -> Bool {
        switch self {
        case .enabled: true
        case .advancedOnly: advancedUser
        case .disabled: false
        }
    }

    static func load(from preferences: UserDefaults) -> Self {
        guard let raw = preferences.string(forKey: preferenceKey),
              let value = Self(rawValue: raw) else { return .enabled }
        return value
    }
}
