# Mac app verification

Check [the release](https://github.com/RationallyPrime/concept-studio/releases/latest) for installed features.
The latest source can include later changes. See [open checks](../../ROADMAP.md) for the next decisions.

## Installer and updates

The [1.2 release](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0)
was signed and notarised. A 1.1 install updated through the public feed and retained
settings, recent films and a saved key. The [upgrade record](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#the-first-public-update)
describes the starting installation. A fresh account and a paid take from that release are separate checks.

## Offline checks

- [Publishing policy](../Tests/ConceptStudioTests/PublishingPolicyTests.swift) covers the private defaults and independent choices described in the [training chapter](manual/Manual.md#run-the-training-job).
- [Practice project](../Tests/ConceptStudioTests/CityLightsManualChecksTests.swift) exercises
  the ready-made scene, empty second scene, saved costs, editing and export.
- [Cut commands](../Tests/ConceptStudioTests/ProductionCutCommandTests.swift) cover stale
  revisions, trim movement and repeated shots.
- [Local connector](../Tests/ConceptStudioTests/StudioConnectorTests.swift) checks film
  access and permitted operations. [Screenplay links](../Tests/ConceptStudioTests/ScreenplayLinkTests.swift)
  exercise repeated cues and coverage.

## Live evidence

- [Render routes](SERVERLESS-RENDER.md#screening-the-render-queues) and [Full scene and repairs](SOLAR-RENDERER.md)
- [Training checks and shutdown](../../pod/docs/POD-STATUS.md)
- [December and earlier Mac checks](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md)
