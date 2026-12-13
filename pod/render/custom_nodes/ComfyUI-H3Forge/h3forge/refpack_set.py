"""Read the RefPack v1 scene format and preserve its native H3 reference order."""

from __future__ import annotations

import json
import math
import re
from collections import defaultdict
from pathlib import Path

import torch
from safetensors import safe_open

VERSION = 1
SUFFIX = ".references.safetensors"
FAMILIES = {"h3", "h3_image", "h3_video"}
MEDIA_LABELS = {"image": "Picture", "video": "Video", "audio": "Audio"}
SUBJECT_ROLES = {"subject", "character", "item"}
ROLE_MEDIA = {
    **dict.fromkeys((*SUBJECT_ROLES, "outfit", "location", "style"), "image"),
    "motion": "video",
    "video": "video",
    "audio": "audio",
    "reference": None,
}
NUMBERED_TAG = re.compile(
    r"(?:Subject|Character|Item|Picture|Video|Audio|Motion|Outfit|Location|Style)\s+(?:\d+|N)", re.I
)


def set_root() -> Path:
    import folder_paths

    return Path(folder_paths.models_dir) / "refpacks" / "references"


def set_path(name: str) -> Path:
    root = set_root().resolve()
    path = (root / name).resolve()
    if not name.endswith(SUFFIX) or Path(name).is_absolute() or not path.is_relative_to(root):
        raise ValueError(f"Invalid RefPack set path: {name!r}.")
    return path


def list_sets() -> list[str]:
    from folder_paths import recursive_search

    names, _ = recursive_search(str(set_root()), excluded_dir_names=[".git"])
    return sorted(name for name in names if name.endswith(SUFFIX))


def _manifest_references(file, path: Path) -> dict:
    manifest = json.loads((file.metadata() or {}).get("bexplains_references", "null"))
    if (
        not isinstance(manifest, dict)
        or manifest.get("format") != "bexplains.references"
        or manifest.get("version") != VERSION
    ):
        raise ValueError(f"{path.name}: expected a RefPack v1 reference set.")
    return manifest.get("references")


def check_image_set(path: Path) -> None:
    """Preflight the saved scene from its header, before loading tensors or running nodes."""
    with safe_open(str(path), framework="pt", device="cpu") as file:
        check_image_groups(_manifest_references(file, path))


def load_set(path: Path) -> dict:
    with safe_open(str(path), framework="pt", device="cpu") as file:
        references = _manifest_references(file, path)
        check_groups(references)
        for group in references["groups"]:
            for entry in group["entries"]:
                for field in ("latent", "vision", "audio_latent"):
                    key = entry.pop(field + "_key", None)
                    if key is not None:
                        entry[field] = file.get_tensor(key)
                check_media(entry)
    return references


def free_id(used: set[int]) -> int:
    return next(i for i in range(1, len(used) + 2) if i not in used)


def subject_ids(groups: list[dict]) -> dict[int, int]:
    numbers: dict[int, int] = {}
    used: set[int] = set()
    subjects = [(i, g) for i, g in enumerate(groups) if g["role"] in SUBJECT_ROLES]
    for index, group in subjects:
        generic = group["role"] == "subject"
        number = group.get("subject_id", group["role_id"] if generic else None)
        if number is None:
            continue
        if (
            type(number) is not int
            or number < 1
            or number in used
            or (generic and number != group["role_id"])
        ):
            raise ValueError(
                "RefPack Subject IDs must be positive and unique, and match generic Subject roles."
            )
        numbers[index] = number
        used.add(number)
    for index, _ in subjects:
        if index not in numbers:
            numbers[index] = free_id(used)
            used.add(numbers[index])
    return numbers


def check_aliases(groups: list[dict]) -> None:
    used: set[str] = set()
    for group in groups:
        alias = group.get("alias", "")
        if (
            not isinstance(alias, str)
            or alias.strip() != alias
            or any(c in alias for c in "<>\n\r")
            or NUMBERED_TAG.fullmatch(alias)
        ):
            raise ValueError(f"Invalid or reserved reference alias: {alias!r}.")
        if alias:
            if alias.casefold() in used:
                raise ValueError(f"Duplicate reference alias: <{alias}>.")
            used.add(alias.casefold())


def check_groups(references: dict) -> None:
    if (
        not isinstance(references, dict)
        or not isinstance(references.get("groups"), list)
        or not references["groups"]
    ):
        raise ValueError("Connect a non-empty BEXPLAINS_REFERENCES bundle.")
    groups = references["groups"]
    roles = set()
    for group in groups:
        if not isinstance(group, dict) or not isinstance(group.get("name"), str):
            raise ValueError("Each RefPack group must have a name.")
        family = group.get("target", group.get("source_target", "h3"))
        if family not in FAMILIES:
            raise ValueError(
                f"Pack '{group['name']}' is for {family}. Re-encode it using an H3 VAE."
            )
        role, number = group.get("role"), group.get("role_id")
        if (
            role not in ROLE_MEDIA
            or type(number) is not int
            or number < 1
            or (role, number) in roles
        ):
            raise ValueError("RefPack roles require positive, unique IDs within each role.")
        roles.add((role, number))
        entries = group.get("entries")
        if not isinstance(entries, list) or not entries:
            raise ValueError(f"RefPack group {group['name']!r} must contain reference media.")
        for entry in entries:
            kind = entry.get("kind") if isinstance(entry, dict) else None
            if kind not in MEDIA_LABELS or ROLE_MEDIA[role] not in (None, kind):
                raise ValueError(f"RefPack role {role!r} cannot contain {kind!r} media.")
    check_aliases(groups)
    subject_ids(groups)


def check_image_groups(references: dict) -> None:
    # A still encoded with the video VAE is valid. Only the media kind matters.
    check_groups(references)
    for group in references["groups"]:
        for entry in group["entries"]:
            if entry["kind"] != "image":
                raise ValueError(
                    f"H3 Image accepts still images only. '{group['name']}' contains "
                    f"{entry['kind']}. Remove that reference or use H3 Ref2VA for video."
                )


def h3_latent(value, kind: str) -> torch.Tensor:
    if not isinstance(value, torch.Tensor) or value.is_nested or not value.is_floating_point():
        raise ValueError(f"Expected a floating-point H3 {kind} reference latent.")
    if kind == "audio":
        valid = value.ndim == 4 and tuple(value.shape[:3]) == (1, 32, 2)
    else:
        if value.ndim == 4:
            value = value.unsqueeze(2)
        valid = value.ndim == 5 and tuple(value.shape[:2]) == (1, 24)
        valid = valid and (kind != "image" or value.shape[2] == 1)
    if not valid or min(value.shape) < 1 or not torch.isfinite(value).all():
        raise ValueError(
            f"Invalid H3 {kind} reference latent shape or values: {tuple(value.shape)}."
        )
    return value


def check_media(entry: dict) -> None:
    kind = entry["kind"]
    if kind == "audio":
        audio = h3_latent(entry.get("audio_latent"), kind)
        if entry.get("ref_audio_t") != audio.shape[-1]:
            raise ValueError("Audio reference length does not match its latent.")
        return
    h3_latent(entry.get("latent"), kind)
    vision = entry.get("vision")
    if (
        not isinstance(vision, torch.Tensor)
        or vision.ndim != 4
        or vision.shape[-1] != 3
        or min(vision.shape) < 1
        or not vision.is_floating_point()
        or not ((vision >= 0) & (vision <= 1)).all()
    ):
        raise ValueError("RefPack vision inputs must be finite RGB frames in [0,1].")
    if kind == "image" and vision.shape[0] != 1:
        raise ValueError("Each image reference requires one vision image.")
    if kind == "video":
        times = list(map(float, entry.get("timestamps", [])))
        if (
            len(times) != vision.shape[0]
            or not all(map(math.isfinite, times))
            or times != sorted(times)
        ):
            raise ValueError(
                "Video references need one ordered, finite timestamp per vision frame."
            )


def target(groups: list[dict]) -> str:
    return "h3_video" if any(e["kind"] != "image" for g in groups for e in g["entries"]) else "h3"


def merge_sets(bundles: list[dict]) -> dict:
    """Append in file order, reserving later IDs in the same file before resolving collisions."""
    groups: list[dict] = []
    used_roles: dict[str, set[int]] = defaultdict(set)
    used_subjects: set[int] = set()
    for bundle in bundles:
        source = bundle["groups"]
        subjects = subject_ids(source)
        reserved_subjects = set(subjects.values())
        reserved_roles: dict[str, set[int]] = defaultdict(set)
        for group in source:
            reserved_roles[group["role"]].add(group["role_id"])
        for index, original in enumerate(source):
            group = dict(original)
            role, role_id = group["role"], group["role_id"]
            if index in subjects:
                number = subjects[index]
                if number in used_subjects:
                    number = free_id(used_subjects | reserved_subjects)
                used_subjects.add(number)
                group["subject_id"] = number
            if role == "subject":
                role_id = group["subject_id"]
            elif role_id in used_roles[role]:
                role_id = free_id(used_roles[role] | reserved_roles[role])
            group["role_id"] = role_id
            used_roles[role].add(role_id)
            groups.append(group)
    check_aliases(groups)
    return {
        **bundles[0],
        "groups": groups,
        "target": target(groups),
        "merged_from": [{k: v for k, v in b.items() if k != "groups"} for b in bundles],
    }


def append_group(references: dict | None, group: dict, entries: list[dict]) -> dict:
    groups = list(references["groups"]) if references else []
    role = group["role"]
    subjects = set(subject_ids(groups).values())
    used = subjects if role == "subject" else {g["role_id"] for g in groups if g["role"] == role}
    added = {"role": role, "role_id": free_id(used), "name": group["name"], "entries": entries}
    if role in SUBJECT_ROLES:
        added["subject_id"] = free_id(subjects)
    groups.append(added)
    check_groups({"groups": groups})
    for entry in entries:
        check_media(entry)
    return {"groups": groups, "target": target(groups)}


def reference_layout(references: dict):
    """Number each modality independently, retaining group and entry order within it."""
    for kind, label in MEDIA_LABELS.items():
        number = 0
        for group_index, group in enumerate(references["groups"]):
            for entry_index, entry in enumerate(group["entries"]):
                if entry["kind"] == kind:
                    number += 1
                    yield group_index, entry_index, entry, f"<{label} {number}>"


def labels_by_entry(layout) -> dict[int, dict[int, str]]:
    labels: dict[int, dict[int, str]] = defaultdict(dict)
    for group, index, _, label in layout:
        labels[group][index] = label
    return labels


FPS = 24
FRAME_STEP = 17
MIN_FRAMES = 5


def visual_entry(kind: str, latent, pixels) -> dict:
    """Pair an existing native H3 encode with the matching tokenizer pixels."""
    latent = h3_latent(latent, kind).detach().cpu().contiguous()
    details = {}
    if kind == "video":
        frames = pixels.shape[0]
        if (
            frames < MIN_FRAMES
            or frames % FRAME_STEP != MIN_FRAMES
            or latent.shape[2] != 2 + (frames - MIN_FRAMES) // FRAME_STEP * 5
        ):
            raise ValueError(
                "RefMod pixels and latent must describe the same H3-aligned 24 fps clip."
            )
        indices = list(range(0, frames, FPS // 2))
        details = {
            "frame_count": frames,
            "fps": float(FPS),
            "timestamps": [i / FPS for i in indices],
        }
        pixels = pixels[indices]
    return {
        "kind": kind,
        "latent": latent,
        "vision": pixels[..., :3].detach().cpu().float().contiguous(),
        **details,
    }


def encode_pictures(vae, images) -> list[dict]:
    """Encode the cockpit's plain picture sockets through the native H3 VAE."""
    from comfy_extras.nodes_minimax_h3 import _resize

    if (
        not isinstance(images, torch.Tensor)
        or images.ndim != 4
        or images.shape[0] < 1
        or images.shape[-1] < 3
    ):
        raise ValueError("A picture socket requires a nonempty RGB image batch.")
    encoder = getattr(vae, "first_stage_model", None)
    names = {cls.__name__ for cls in type(encoder).__mro__}
    image_vae = bool(names & {"PH3ImageVAE", "MiniMaxH3ImageVAE"}) or (
        "MiniMaxH3VideoVAE" in names
        and (getattr(encoder, "still_frame", None) is not None or getattr(vae, "not_video", False))
    )
    if image_vae:
        from comfy_extras.nodes_minimax_h3 import _image_refs, _size_short_edge

        refs = {f"image_{i + 1}": images[i : i + 1] for i in range(images.shape[0])}
        _, visions, blocks = _image_refs(
            refs,
            vae,
            lambda w, h: _size_short_edge(w, h, 1024, 1024),
            lambda w, h: _size_short_edge(w, h, 1024, 2048),
        )
        return [visual_entry("image", b["latent"], v) for b, v in zip(blocks, visions, strict=True)]
    if "MiniMaxH3VideoVAE" not in names:
        raise ValueError("Connect the native MiniMax H3 Image or Video VAE.")
    h, w = images.shape[1:3]
    scale = min(1.0, math.sqrt(700_000 / (w * h)), 2048 / min(w, h))
    width, height = (max(32, round(side * scale / 32) * 32) for side in (w, h))
    entries = []
    for image in images:
        pixels = _resize(image[None, ..., :3], width, height, "disabled")
        entries.append(visual_entry("image", vae.encode(pixels), pixels))
    return entries
