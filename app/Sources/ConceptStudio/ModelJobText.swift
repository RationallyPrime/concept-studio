import ConceptCore

/// How each job reads under Models in Settings. A new job gets its words here.
extension ModelJob {
    enum Group: String, CaseIterable {
        case training = "Training"
        case film = "World and film"
        case media = "Pictures and voices"
        case help = "Help"
    }

    var group: Group {
        switch self {
        case .caption, .captionReview, .datasetAdvice, .draftBoundary, .assignConcepts, .compareCheckpoints,
             .judgeReport: .training
        case .describeReference, .writeShotPrompt, .checkWording, .directReveal, .stageScene, .nameTake, .reviewCut,
             .directorNote, .explainControl, .cockpitWriter: .film
        case .improvePicturePrompt, .makePicture, .speakLines: .media
        case .answerHelp, .explainFailure: .help
        }
    }

    var title: String {
        switch self {
        case .caption: "Caption pictures and clips"
        case .captionReview: "Check each caption"
        case .datasetAdvice: "Give advice on your training set"
        case .draftBoundary: "Draft what a concept should learn"
        case .assignConcepts: "Say who or what is in each picture"
        case .compareCheckpoints: "Read sample pictures from training"
        case .judgeReport: "Score a finished training run"
        case .describeReference: "Describe a character, place or item"
        case .writeShotPrompt: "Write shot prompts"
        case .checkWording: "Check shot wording"
        case .directReveal: "Decide when someone is first seen"
        case .stageScene: "Place people in Blockout from a sentence"
        case .nameTake: "Name each take"
        case .reviewCut: "Review your cut"
        case .directorNote: "Turn your note into a fix"
        case .explainControl: "Explain a Cockpit control"
        case .answerHelp: "Answer “how do I…” from the manual"
        case .explainFailure: "Explain a failure"
        case .cockpitWriter: "Write prompts on your ComfyUI server"
        case .improvePicturePrompt: "Improve a picture direction"
        case .makePicture: "Make and edit pictures"
        case .speakLines: "Speak lines in voice casting"
        }
    }

    /// Can be about a film, so Studio asks before it first goes to a lab.
    var readsFilms: Bool {
        switch self {
        case .describeReference, .writeShotPrompt, .checkWording, .directReveal, .stageScene, .nameTake, .reviewCut,
             .directorNote, .improvePicturePrompt, .makePicture, .speakLines: true
        default: false
        }
    }

    /// Sends pictures, so only a model that reads them can do it.
    var sendsPictures: Bool {
        switch self {
        case .caption, .captionReview, .datasetAdvice, .draftBoundary, .assignConcepts, .compareCheckpoints,
             .describeReference, .reviewCut, .directorNote, .improvePicturePrompt: true
        default: false
        }
    }

    /// Sends sound on its own, to a model that hears it.
    var sendsSound: Bool {
        self == .reviewCut
    }

    /// Can be given a clip as it is, with its sound.
    var sendsClips: Bool {
        switch self {
        case .caption, .captionReview, .describeReference: true
        default: false
        }
    }
}
