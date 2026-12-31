# Training worker verification

A result applies to the tested image and provider configuration. Match the image, account
and storage mode before using it to diagnose a current job.

| Question | Evidence |
| --- | --- |
| Which services can this image run? | [Image catalogue](../images/README.md) and [agent contract](POD-SPEC.md) |
| Which recipes have been tried? | [Training model table](../../docs/model-table.md) |
| What happens at the spending limit? | [Mac watchdog tests](../../app/Tests/ConceptStudioTests/PodWatchdogTests.swift) and [agent tests](../agent/tests/) |
| Which takes ran on the queues? | [Serverless results](../../app/docs/SERVERLESS-RENDER.md#screening-the-render-queues) |

On 13 December a Secure Cloud training pod stopped itself after the spending cap
had already been reached. This verified immediate enforcement on that configuration.
See the [live record](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/app/docs/APP-STATUS.md#secure-cloud-spending-guard)
and [earlier worker runs](https://github.com/RationallyPrime/concept-studio/blob/99077c99f0a4724bd01f9bf3479c3d6226fae38a/pod/docs/POD-STATUS.md)
for the exact scope. Track [outstanding checks](../../ROADMAP.md) separately.
