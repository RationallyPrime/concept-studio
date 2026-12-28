import Foundation

enum StudioWorkspace: Equatable, Sendable {
    case training, shots, cockpit, adapterLibrary, compute
    case adapter(UUID)
    case production(UUID), castWorld(UUID), screenplay(UUID)
    case sceneShots(UUID, String), sceneEdit(UUID, String)

    var isTraining: Bool {
        switch self {
        case .training, .adapter: true
        default: false
        }
    }

    var isProduction: Bool {
        switch self {
        case .production, .castWorld, .screenplay, .sceneShots, .sceneEdit: true
        default: false
        }
    }

    var isShots: Bool {
        switch self {
        case .shots, .sceneShots: true
        default: false
        }
    }
}
