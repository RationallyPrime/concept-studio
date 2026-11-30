enum StudioContextHelp {
    static let shotsTerms: [StudioTerm] = [
        .shotsWorkspace,
        .shotsScene,
        .shotsShot,
        .shotsBlocking,
        .shotsMark,
        .shotsHold,
        .shotsGait,
        .shotsGuideFrame,
        .shotsPackage,
        .shotsFrameGrid,
        .shotsCanvas,
        .shotsLookThrough,
        .shotsAimLock,
    ]
}

extension StudioStep {
    var definitionTerms: [StudioTerm] {
        switch self {
        case .images: [.trainingData, .caption, .resolution, .fps, .duplicates, .upscaling, .mask, .crop, .exposureEV]
        case .concepts: [.concept, .conceptBoundary, .trigger, .classNoun, .lora]
        case .mapping: [.mapping, .locator, .conceptBoundary, .sface, .comparisonGrid]
        case .captioning: [
                .provider, .gateway, .captionFormat, .captionSkill, .reviewer,
                .tokens, .thinking, .structuredOutput, .vllm, .capQwen, .trainAudio,
            ]
        case .review: [.caption, .reviewer, .conceptBoundary]
        case .publish: [.dataset, .datasetRevision, .keychain, .cloudGPU, .gatedModel]
        case .pods: [
                .cloudGPU, .secureVsCommunityCloud, .gpu, .vram,
                .networkStorage, .podDisk, .containerImage, .trainer, .budget,
            ]
        case .training: [.baseModel, .trainer, .lora, .trainingSteps, .learningRate, .rank, .batchSize, .gatedModel]
        case .monitor: [.loss, .tensorBoard, .checkpoint, .safetensors, .seed, .prompt, .budget]
        }
    }
}
