"""Take-wide RefPack labels, overlap selection and A/V token counts."""

from __future__ import annotations

from itertools import combinations

from . import refpack_prompt, refpack_set


def tags(text: str) -> set[str]:
    return {tag.casefold() for tag in refpack_prompt.TAG.findall(text)}


def selection(references: dict, prompts: list[str], layouts, declared=None):
    """Keep both beats' own references across each overlap, without propagating across other seams."""
    layout = list(refpack_set.reference_layout(references))
    groups = references["groups"]
    subjects = refpack_set.subject_ids(groups)
    media = refpack_set.labels_by_entry(layout)
    group_labels = []
    for index, group in enumerate(groups):
        labels = set(media[index].values())
        if index in subjects:
            labels.add(f"<Subject {subjects[index]}>")
        if group["role"] in refpack_prompt.TYPED_ROLES:
            labels.add(f"<{group['role'].title()} {group['role_id']}>")
        if group.get("alias"):
            labels.add(f"<{group['alias']}>")
        group_labels.append({label.casefold() for label in labels})

    # A visual group and a separately built voice track from the same asset move together.
    companions: dict[tuple[str, str | int], set[int]] = {}
    for index, group in enumerate(groups):
        key = ("asset", group["slug"]) if group.get("slug") else ("group", index)
        companions.setdefault(key, set()).add(index)
    beat_tags = [tags(prompt) for prompt in prompts]
    frozen = (
        declared
        if declared is not None and any(labels is not None for labels in declared)
        else None
    )
    if frozen is not None:
        known_media = {label for _, _, _, label in layout}
        if len(frozen) != len(prompts) or any(
            not isinstance(labels, list)
            or any(not isinstance(label, str) or label not in known_media for label in labels)
            for labels in frozen
        ):
            raise ValueError("Each beat needs valid take-wide labels for its frozen RefPacks.")
        explicit = [set(label.casefold() for label in labels) for labels in frozen]
    else:
        explicit = beat_tags
    active = [set() for _ in prompts]
    for members in companions.values():
        labels = set().union(*(group_labels[index] for index in members))
        uses = [index for index, mentioned in enumerate(explicit) if labels & mentioned]
        shared = any(groups[index].get("shared_in_take") for index in members)
        # An unscoped reference (for example a set plate) stays shared across the take.
        for index in range(len(prompts)) if shared or (frozen is None and not uses) else uses:
            active[index].update(members)

    kept = [set(indices) for indices in active]
    for windows in layouts:
        for (left, lo, hi), (right, later_lo, later_hi) in combinations(windows, 2):
            if left != right and max(lo, later_lo) < min(hi, later_hi):
                kept[left].update(active[right])
                kept[right].update(active[left])
    result = [
        (
            tuple(i for i, (group, _, _, _) in enumerate(layout) if group in indices),
            set().union(*(labels for i, labels in enumerate(group_labels) if i not in indices)),
        )
        for indices in kept
    ]
    if frozen is not None:
        for index, (mentioned, (_, dropped)) in enumerate(zip(beat_tags, result, strict=True), 1):
            if missing := mentioned & dropped:
                raise ValueError(
                    f"Beat {index} uses {', '.join(sorted(missing))} outside its frozen RefPack selection. "
                    "Regenerate the app's beat plan before rendering."
                )
    return result


def target_rows(latents, width, height, *, full_audio_frames=None):
    # H3 emits 17 frames per 5 ticks (1,4,4,4,4). Allow a rounding tick for any window origin.
    frames = latents // 5 * 17 + latents % 5 * 4
    audio = (frames * 5 + 2) // 3 + 1
    if full_audio_frames is not None:
        audio = max(audio, (full_audio_frames * 5 + 2) // 3)
    return latents * (width // 32) * (height // 32) + 2 * audio


def reference_rows(entry, take_latents):
    if entry["kind"] == "audio":
        return 2 * entry["audio_latent"].shape[-1]
    shape = entry["latent"].shape
    time = min(shape[2], take_latents) if entry["kind"] == "video" else 1
    return time * ((shape[-2] + 1) // 2) * ((shape[-1] + 1) // 2)


def receipt(references, selected, layouts, width, height, take_latents, full_audio_frames=None):
    """What each window carries, for the record. References are never refused for their size."""
    media = list(refpack_set.reference_layout(references))
    costs = [reference_rows(entry, take_latents) for _, _, entry, _ in media]
    longest = [0] * len(selected)
    for windows in layouts:
        for index, lo, hi in windows:
            longest[index] = max(longest[index], hi - lo)
    return [
        {
            "labels": [media[i][3] for i in keep],
            "reference_tokens": sum(costs[i] for i in keep),
            "target_tokens": target_rows(
                length, width, height, full_audio_frames=full_audio_frames
            ),
        }
        for (keep, _), length in zip(selected, longest, strict=True)
    ]


def filter_payload(payload: dict, keep) -> dict:
    """The native payload with only ``keep`` references, minus its prebuilt layout.

    ``cond_video_latents`` / ``cond_audio_latents`` are the keyframe latents
    followed by one entry per reference that carries that stream, in reference
    order (ComfyUI ``MiniMaxH3._cond_latents``). The rows are consumed
    positionally against the packed layout, so they are filtered in step with
    ``refs`` and anything that does not add up fails instead of misaligning.
    """
    refs = list(payload.get("refs") or ())
    kept = set(keep)
    out = {key: value for key, value in payload.items() if key != "layout"}
    out["refs"] = [refs[i] for i in keep]
    keyframes = payload.get("keyframes") or ()
    streams = (
        (
            "cond_video_latents",
            [i for i, block in enumerate(refs) if "latent" in block],
            sum(1 for kf in keyframes if kf.get("latent") is not None),
        ),
        (
            "cond_audio_latents",
            [i for i, block in enumerate(refs) if block.get("audio_latent") is not None],
            sum(1 for kf in keyframes if kf.get("audio_latent") is not None),
        ),
    )
    for key, owners, lead in streams:
        if key not in payload:
            continue
        latents = list(payload[key])
        if len(latents) != lead + len(owners):
            raise ValueError(
                f"{key} holds {len(latents)} entries where {lead} keyframe + {len(owners)} reference "
                "entries were expected; cannot select references per beat on this ComfyUI version"
            )
        out[key] = latents[:lead] + [
            z for i, z in zip(owners, latents[lead:], strict=False) if i in kept
        ]
    return out
