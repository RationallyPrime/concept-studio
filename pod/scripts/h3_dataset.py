#!/usr/bin/env python3
"""Admit full approved H3 clips and group by exact frame count for the pinned loader.

A dataset holding ``pairs.json`` is a paired reference set instead: each target picture is trained
against its own ordered reference pictures, and nothing else in the folder becomes a target.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import shutil
import subprocess
from fractions import Fraction
from itertools import pairwise
from pathlib import Path
from typing import Any

VIDEO_SUFFIXES = frozenset({".mp4", ".mov", ".m4v"})
IMAGE_SUFFIXES = frozenset({".jpg", ".jpeg", ".png", ".webp"})
PAIRS_FILE = "pairs.json"
# The reference roles a picture can play, in the app's own vocabulary. The pinned trainer reads at
# most three ordered control folders (``control_path_1`` to ``control_path_3``).
PAIR_ROLES = frozenset({"subject", "character", "item", "outfit", "location", "reference", "style"})
MAX_CONTROLS = 3


def probe_clip(media: Path, resolution: int) -> dict[str, int]:
    result = subprocess.run(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-count_frames",
            "-show_frames",
            "-show_entries",
            "stream=nb_read_frames,width,height,avg_frame_rate,time_base,duration:frame=best_effort_timestamp_time",
            "-of",
            "json",
            str(media),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    try:
        probe = json.loads(result.stdout)
        stream = probe["streams"][0]
        frames, width, height = (int(stream[key]) for key in ("nb_read_frames", "width", "height"))
        fps, tick = (float(Fraction(stream[key])) for key in ("avg_frame_rate", "time_base"))
        duration = float(stream["duration"])
        timestamps = [float(row["best_effort_timestamp_time"]) for row in probe["frames"]]
        if (
            result.returncode
            or len(timestamps) != frames
            or tick <= 0
            or not all(math.isfinite(v) for v in [fps, tick, duration, *timestamps])
        ):
            raise ValueError("incomplete decoded timing")
    except (ValueError, KeyError, IndexError, TypeError, ZeroDivisionError):
        raise ValueError(f"Cannot verify the complete approved H3 clip {media.name}") from None
    if not 5 <= frames <= 243 or frames % 17 != 5 or width % 32 or height % 32:
        raise ValueError(
            f"H3 clip {media.name} needs 17n+5 frames (5–243) and 32-aligned dimensions; "
            "approve its H3 segment in Images before captioning/training"
        )
    if width <= 0 or height <= 0 or width * height > resolution**2:
        raise ValueError(
            f"H3 clip {media.name} exceeds the training resolution cap. Increase the cap or "
            "approve a smaller segment in Images; the trainer will not crop approved clips"
        )
    # A coarse container tick is not permission to substitute 30/23.976 fps timing.
    tolerance = 0.000001  # ffprobe decimal timestamp rounding only
    intervals = [right - left for left, right in pairwise(timestamps)]
    intervals.append(duration - (timestamps[-1] - timestamps[0]))
    if abs(fps - 24) > 0.00001 or any(
        interval <= 0 or abs(interval - 1 / 24) > tolerance for interval in intervals
    ):
        raise ValueError(
            f"H3 clip {media.name} must have constant 24 fps timing. Choose a matching segment "
            "in Images; footage is never silently retimed"
        )
    return {"frames": frames, "width": width, "height": height, "fps": 24}


def read_pairs(dataset: Path) -> dict[str, Any] | None:
    """The paired-reference manifest, checked for shape; None for an ordinary dataset."""
    manifest = dataset / PAIRS_FILE
    if manifest.is_symlink():
        raise ValueError("pairs.json must be a regular file")
    if not manifest.is_file():
        return None
    raw = json.loads(manifest.read_text(encoding="utf-8"))
    roles = raw.get("roles") if isinstance(raw, dict) else None
    pairs = raw.get("pairs") if isinstance(raw, dict) else None
    if not isinstance(raw, dict) or raw.get("version") != 1:
        raise ValueError("pairs.json must be a version 1 manifest")
    if (
        not isinstance(roles, list)
        or not 1 <= len(roles) <= MAX_CONTROLS
        or len(set(roles)) != len(roles)
        or not set(roles) <= PAIR_ROLES
    ):
        raise ValueError(
            f"pairs.json roles must be one to {MAX_CONTROLS} different roles from "
            f"{sorted(PAIR_ROLES)}, in picture order"
        )
    if not isinstance(pairs, list) or not pairs:
        raise ValueError("pairs.json needs at least one pair")
    for pair in pairs:
        # Each reference is named by its role, so a picture cannot sit in another role's slot.
        if not isinstance(pair, dict) or set(pair) != {"target", *roles}:
            raise ValueError(f"Every pair needs exactly a target and {', '.join(roles)}")
        if not all(isinstance(value, str) and value for value in pair.values()):
            raise ValueError("Every pair entry must name a file in the dataset")
    return {"roles": roles, "pairs": pairs}


def paired_groups(
    cfg: dict[str, Any], run_dir: Path, dataset: Path, manifest: dict[str, Any]
) -> list[dict[str, Any]]:
    """One still group whose targets each carry their own ordered reference pictures."""
    roles: list[str] = manifest["roles"]
    caption_ext = "." + cfg["dataset"]["caption_ext"].lstrip(".")
    if cfg["batch_size"] != 1:
        # The pinned trainer requires matching reference shapes inside a batch.
        raise ValueError("Paired reference training needs batch size 1")
    # These steps rewrite or copy the target list by source file name, which would detach every
    # target from its references. Refused until each carries the pairing through.
    if cfg.get("augmentation", "none") != "none":
        raise ValueError("Paired reference training does not support augmentation yet")
    if cfg.get("regularization"):
        raise ValueError("Paired reference training does not support a regularization set yet")
    if (dataset / "training_masks").exists():
        raise ValueError("Paired reference training does not support training masks yet")

    def member(name: str, purpose: str) -> Path:
        file = dataset / name
        if file.is_symlink() or not file.is_file():
            raise ValueError(f"{purpose} {name} is missing from the dataset")
        if dataset.resolve() not in file.resolve().parents:
            raise ValueError(f"{purpose} {name} must stay inside the dataset")
        if file.suffix.lower() not in IMAGE_SUFFIXES:
            raise ValueError(f"{purpose} {name} must be a still picture")
        return file

    def digest(file: Path) -> str:
        return hashlib.sha256(file.read_bytes()).hexdigest()

    rows: list[tuple[Path, list[Path]]] = []
    answers: dict[str, str] = {}
    references: dict[str, str] = {}
    for pair in sorted(manifest["pairs"], key=lambda item: item["target"]):
        target = member(pair["target"], "Target")
        caption = target.with_suffix(caption_ext)
        if caption.is_symlink() or not caption.is_file():
            raise ValueError(f"Target {pair['target']} needs its saved caption")
        controls = [member(pair[role], f"The {role} reference") for role in roles]
        # The answer must never be visible among its own references, under any file name.
        answer = digest(target)
        if answer in answers:
            raise ValueError(f"pairs.json lists the same target twice: {pair['target']}")
        answers[answer] = pair["target"]
        seen = {answer: "target"}
        for role, control in zip(roles, controls, strict=True):
            shown = digest(control)
            clash = seen.setdefault(shown, role)
            if clash != role:
                raise ValueError(
                    f"{pair['target']}: the {role} reference is the same picture as the {clash}"
                )
            references.setdefault(shown, pair[role])
        rows.append((target, controls))
    # A picture learnt as one pair's answer may not be shown as another's reference, whatever
    # its file is called: compare what the pictures are, not where they sit.
    for shown, name in references.items():
        if shown in answers:
            raise ValueError(
                f"{name} is a target in one pair and a reference in another ({answers[shown]})"
            )
    targets = [target.resolve() for target, _ in rows]
    listed = set(targets) | {control.resolve() for _, controls in rows for control in controls}
    stray = sorted(
        p.relative_to(dataset).as_posix()
        for p in dataset.rglob("*")
        if p.suffix.lower() in IMAGE_SUFFIXES | VIDEO_SUFFIXES
        and "training_masks" not in p.relative_to(dataset).parts
        and p.resolve() not in listed
    )
    if stray:
        raise ValueError(f"{stray[0]} is not in pairs.json; list it or remove it before training")

    root = run_dir / "h3-inputs"
    if root.is_symlink():
        raise ValueError("H3 input view must not be a symbolic link")
    if root.exists():
        shutil.rmtree(root)
    folder = root / "pairs-targets"
    folder.mkdir(parents=True)
    control_folders = [root / f"pairs-controls-{index + 1}" for index in range(len(roles))]
    for control_folder in control_folders:
        control_folder.mkdir()
    facts = []
    for index, (target, controls) in enumerate(rows):
        # The pinned loader pairs a control with its target by file name; private aliases make
        # that name unique even when source pictures share one.
        alias = f"input-{index:06d}"
        (folder / f"{alias}{target.suffix.lower()}").symlink_to(target.resolve())
        (folder / f"{alias}.txt").symlink_to(target.with_suffix(caption_ext).resolve())
        for control_folder, control in zip(control_folders, controls, strict=True):
            (control_folder / f"{alias}{control.suffix.lower()}").symlink_to(control.resolve())
        facts.append(
            {
                "file": target.relative_to(dataset).as_posix(),
                "frames": 1,
                "alias": alias,
                "references": [
                    {
                        "picture": position + 1,
                        "role": role,
                        "file": control.relative_to(dataset).as_posix(),
                    }
                    for position, (role, control) in enumerate(zip(roles, controls, strict=True))
                ],
            }
        )
    (run_dir / "h3-inputs.json").write_text(json.dumps(facts, indent=2) + "\n")
    return [
        {
            "folder_path": str(folder),
            "caption_ext": "txt",
            "num_frames": 1,
            "fps": 24,
            "auto_frame_count": False,
            "shrink_video_to_frames": True,
            "do_audio": False,
            "buckets": True,
            "bucket_tolerance": 32,
            "square_crop": False,
            "random_crop": False,
            "random_scale": False,
            "resolution": list(cfg["resolution"]),
            **{
                f"control_path_{index + 1}": str(control_folder)
                for index, control_folder in enumerate(control_folders)
            },
        }
    ]


def dataset_groups(cfg: dict[str, Any], run_dir: Path) -> list[dict[str, Any]]:
    dataset = Path(cfg["dataset"]["path"])
    manifest = read_pairs(dataset)
    if manifest is not None:
        return paired_groups(cfg, run_dir, dataset, manifest)
    media = sorted(
        p
        for p in dataset.rglob("*")
        if p.suffix.lower() in IMAGE_SUFFIXES | VIDEO_SUFFIXES
        and "training_masks" not in p.relative_to(dataset).parts
    )
    groups: dict[int, list[Path]] = {}
    facts: list[dict[str, Any]] = []
    for file in media:
        if file.is_symlink() or not file.is_file():
            raise ValueError("H3 approved inputs must be regular media files")
        caption = file.with_suffix("." + cfg["dataset"]["caption_ext"].lstrip("."))
        if caption.is_symlink() or not caption.is_file():
            raise ValueError(f"H3 approved input {file.name} needs its saved caption")
        fact = (
            probe_clip(file, max(cfg["resolution"]))
            if file.suffix.lower() in VIDEO_SUFFIXES
            else {"frames": 1}
        )
        groups.setdefault(fact["frames"], []).append(file)
        facts.append({"file": file.relative_to(dataset).as_posix(), **fact})
    if not groups:
        raise ValueError("H3 training needs approved captioned images or clips")
    # A private view of the admitted dataset, not duplicate media bytes. The source path is
    # stable on Resume (pinned repull restores it); the view is rebuilt for each invocation.
    root = run_dir / "h3-inputs"
    if root.is_symlink():
        raise ValueError("H3 input view must not be a symbolic link")
    if root.exists():
        shutil.rmtree(root)
    root.mkdir()
    rows = []
    for count, files in sorted(groups.items()):
        folder = root / f"frames-{count}"
        folder.mkdir()
        for index, file in enumerate(files):
            # Nested dataset basenames may collide. Private aliases keep each caption paired.
            target = folder / f"input-{index:06d}{file.suffix.lower()}"
            target.symlink_to(file.resolve())
            target.with_suffix(".txt").symlink_to(
                file.with_suffix("." + cfg["dataset"]["caption_ext"].lstrip(".")).resolve()
            )
        rows.append(
            {
                "folder_path": str(folder),
                "caption_ext": "txt",
                "num_frames": count,
                "fps": 24,
                "auto_frame_count": False,
                "shrink_video_to_frames": True,
                "do_audio": count > 1 and cfg["train_audio"],
                "buckets": True,
                "bucket_tolerance": 32,
                "square_crop": False,
                "random_crop": False,
                "random_scale": False,
                "resolution": [max(cfg["resolution"])] if count > 1 else list(cfg["resolution"]),
            }
        )
    (run_dir / "h3-inputs.json").write_text(json.dumps(facts, indent=2) + "\n")
    return rows


if __name__ == "__main__":
    argparse.ArgumentParser(description=__doc__).parse_args()
