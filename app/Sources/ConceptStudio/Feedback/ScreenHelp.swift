import SwiftUI

/// Every screen's place in the bundled manual. `scripts/manual.py` checks that each anchor exists.
enum ScreenHelp: CaseIterable {
    case welcome, production, castWorld, screenplay, shotSetup, shotCast, shotStaging, shotTakes, blockout
    case sceneEdit, compute, adapterLibrary, cockpit, images, concepts, mapping, captioning, review, publish
    case pods, training, monitor, settings, filmSetup, renderReview, takeReview, mediaViewer, failure

    var anchor: String {
        switch self {
        case .welcome: "find-your-way-around"
        case .production: "from-production-to-edit"
        case .castWorld: "build-a-cast-you-can-reuse"
        case .screenplay: "follow-the-script-through-the-cut"
        case .shotSetup: "set-up-the-night-bus-shot"
        case .shotCast: "match-references-to-the-shot"
        case .shotStaging: "guide-the-opening-and-closing-frames"
        case .shotTakes: "compare-takes"
        case .blockout: "rehearse-in-blockout"
        case .sceneEdit: "cut-the-scene"
        case .compute: "manage-cost-and-storage"
        case .adapterLibrary: "import-and-compare-adapters"
        case .cockpit: "pay-for-one-job-or-rent-a-machine"
        case .images: "build-the-examples"
        case .concepts: "train-an-adapter"
        case .mapping: "check-who-appears"
        case .captioning: "caption-train-and-keep-the-result"
        case .review: "review-captions-beside-their-pictures"
        case .publish: "run-the-training-job"
        case .pods: "run-the-training-job"
        case .training: "run-the-training-job"
        case .monitor: "bring-the-result-home"
        case .settings: "connect-accounts"
        case .filmSetup: "set-up-a-serverless-take"
        case .renderReview: "review-the-cost-and-render"
        case .takeReview: "compare-takes"
        case .mediaViewer: "review-the-source-pictures"
        case .failure: "resolve-common-issues"
        }
    }
}

/// The one Help control: the same label and symbol on every screen, at the top right.
struct ScreenHelpButton: View {
    let screen: ScreenHelp

    var body: some View {
        Button { ManualWindow.shared.show(screen.anchor) } label: {
            Label("Help", systemImage: "questionmark.circle").labelStyle(.titleAndIcon)
        }
        .buttonStyle(.plain)
        .font(.system(size: 13))
        .fixedSize()
        .help("Open the manual at this screen (⌥⌘/)")
        .accessibilityLabel("Help for this screen")
    }
}

@MainActor
extension StudioSession {
    var screenHelp: ScreenHelp {
        if !hasOpenFolder, ![.adapterLibrary, .compute].contains(workspace) { return .welcome }
        switch workspace {
        case .production: return .production
        case .castWorld: return .castWorld
        case .screenplay: return .screenplay
        case .sceneShots:
            if editingBlockout { return .blockout }
            return switch shotStep {
            case .setup: .shotSetup
            case .cast: .shotCast
            case .staging: .shotStaging
            case .takes: .shotTakes
            }
        case .sceneEdit: return .sceneEdit
        case .compute: return .compute
        case .adapterLibrary: return .adapterLibrary
        case .cockpit: return .cockpit
        case .shots: return .blockout
        case .training, .adapter: return (step ?? .images).screenHelp
        }
    }
}

extension StudioStep {
    var screenHelp: ScreenHelp {
        switch self {
        case .images: .images
        case .concepts: .concepts
        case .mapping: .mapping
        case .captioning: .captioning
        case .review: .review
        case .publish: .publish
        case .pods: .pods
        case .training: .training
        case .monitor: .monitor
        }
    }
}
