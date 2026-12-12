"""Take-wide RefPack labels, overlap selection and packed A/V row budgets."""

from __future__ import annotations

from itertools import combinations

from . import refpack_prompt, refpack_set


class WindowBudgetError(ValueError):
    """A layout needs shorter windows or fewer reference rows."""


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


def budget(references, selected, layouts, width, height, cap, take_latents, full_audio_frames=None):
    allowance = target_rows(cap, width, height)
    media = list(refpack_set.reference_layout(references))
    costs = [reference_rows(entry, take_latents) for _, _, entry, _ in media]
    longest = [0] * len(selected)
    for windows in layouts:
        for index, lo, hi in windows:
            longest[index] = max(longest[index], hi - lo)
    receipt = []
    for index, ((keep, _), length) in enumerate(zip(selected, longest, strict=True), 1):
        ref_rows = sum(costs[i] for i in keep)
        rows = target_rows(length, width, height, full_audio_frames=full_audio_frames)
        if rows + ref_rows > allowance:
            remedy = (
                "Shorten the clip or use fewer references."
                if len(selected) == 1
                else "Add a beat, reduce overlap or use fewer references."
            )
            raise WindowBudgetError(
                f"Beat {index} needs {rows + ref_rows:,} A/V tokens including {ref_rows:,} reference tokens, "
                f"above its {allowance:,}-token window budget. {remedy}"
            )
        receipt.append(
            {
                "labels": [media[i][3] for i in keep],
                "reference_tokens": ref_rows,
                "target_tokens": rows,
                "budget_tokens": allowance,
            }
        )
    return receipt
