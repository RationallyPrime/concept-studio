"""Run folders: paths, manifests, frames, shot selection and the moves that keep a run consistent."""

import gc
import json
import re
import shutil
import time
from datetime import UTC, datetime
from pathlib import Path

import comfy.model_management as mm
import folder_paths
import numpy as np
import torch
from PIL import Image


def write_json(path, value):
    temporary = path.with_suffix(".part.json")
    temporary.write_text(json.dumps(value, indent=2) + "\n")
    temporary.replace(path)


SCRATCH_RUNS = "MMH3_sequences"
STUDIO_RUNS = "production/projects"


def run_base(run_name, project="", scene="", shot=""):
    """A run's folder under output, before its number. With a project, scene and shot it mirrors the production
    tree, so output/production syncs straight onto production/. Without them it is a scratch run."""
    project, scene, shot = project.strip(), scene.strip(), shot.strip()
    if not (project or scene or shot):
        return f"{SCRATCH_RUNS}/{run_name}"
    if not (project and scene and shot):
        raise ValueError(
            "Fill in project, scene and shot together, or leave all three empty for a scratch run."
        )
    for label, value in (
        ("Project", project),
        ("Scene", scene),
        ("Shot", shot),
        ("Run name", run_name),
    ):
        if not value or value in (".", "..") or "/" in value or "\\" in value:
            raise ValueError(f"{label} {value!r} must be a single folder name.")
    return f"{STUDIO_RUNS}/{project}/scenes/{scene}/shots/{shot}/runs/{run_name}"


def run_path(run):
    """`run` is relative to output."""
    output = Path(folder_paths.get_output_directory()).resolve()
    path = (output / run).resolve()
    roots = (output / SCRATCH_RUNS, output / STUDIO_RUNS)
    if path in roots or not any(path.is_relative_to(root) for root in roots):
        raise ValueError(
            f"Use a nonempty run name inside output/{SCRATCH_RUNS} or output/{STUDIO_RUNS}."
        )
    return path


def run_directory(run):
    path = run_path(run)
    path.mkdir(parents=True, exist_ok=True)
    return path


def folder_name(base, number=0, draft=False):
    name = f"{base}_{number:03d}" if number else base
    return f"{name}_draft" if draft else name


def read_manifest(directory):
    path = directory / "manifest.json"
    return json.loads(path.read_text()) if path.exists() else {"clips": {}}


def saved_indices(manifest):
    return sorted(int(index) for index in manifest["clips"])


def clip_span(index, record):
    """The shot numbers a record holds: a take is saved under its first beat and holds every beat's number."""
    first, last = record.get("take", {}).get("covers", (index, index))
    return range(int(first), int(last) + 1)


def covering(manifest):
    """Shot number -> the saved record holding it."""
    return {
        number: int(key)
        for key, record in manifest["clips"].items()
        for number in clip_span(int(key), record)
    }


def next_clip(manifest):
    return max(covering(manifest), default=0) + 1


def take_start(manifest, first_shot, action):
    """First beat and, for a reroll, the saved take that supplies the last beat."""
    if action != "reroll last":
        return first_shot or next_clip(manifest), None
    saved = saved_indices(manifest)
    if not saved:
        raise ValueError("There is no saved take to reroll.")
    index = saved[-1]
    record = manifest["clips"][str(index)]
    if "take" not in record:
        raise ValueError(
            f"Shot {index} was relayed, not a long take; set Long take to relay to reroll it."
        )
    return record["take"]["covers"][0], record


def has_clips(directory):
    return directory.is_dir() and (
        bool(read_manifest(directory)["clips"])
        or any(
            any(directory.glob(pattern)) for pattern in ("shot_*.mp4", "clip_*.mp4", "*-Take*.mp4")
        )
    )


def next_free_run(base, number, draft):
    """The first numbered folder after `number` that holds no shots."""
    while True:
        number += 1
        name = folder_name(base, number, draft)
        if not has_clips(run_path(name)):
            return name, number


def timestamp():
    return datetime.now(UTC).strftime("%Y%m%d-%H%M%S")


def now_iso():
    return datetime.now(UTC).isoformat(timespec="seconds")


class Stopwatch:
    """Seconds per stage of one shot. Each lap waits for queued GPU work, so a stage is charged for its own kernels."""

    def __init__(self):
        self.seconds = {}
        self.last = self.now()

    @staticmethod
    def now():
        if torch.cuda.is_available():
            torch.cuda.synchronize()
        return time.perf_counter()

    def lap(self, stage):
        now = self.now()
        self.seconds[stage] = self.seconds.get(stage, 0.0) + now - self.last
        self.last = now

    def record(self):
        """For the manifest: stages in the order they first ran, plus the total. Stages that were off (0.00 s) drop."""
        return {
            **{stage: round(value, 2) for stage, value in self.seconds.items() if round(value, 2)},
            "total": round(sum(self.seconds.values()), 2),
        }


def timing_line(label, timing):
    """'shot 3: 41 s (condition 3 · sample 33 · decode 4 · save 1)', leaving out stages under half a second."""
    stages = " · ".join(
        f"{stage} {value:.0f}"
        for stage, value in timing.items()
        if stage != "total" and value >= 0.5
    )
    return f"{label}: {timing['total']:.0f} s" + (f" ({stages})" if stages else "")


def save_frame(path, frame):
    pixels = (frame[0].cpu().clamp(0, 1) * 255).round().byte().numpy()
    Image.fromarray(pixels).save(path, format="PNG")


def load_frame(path):
    with Image.open(path) as image:
        return torch.from_numpy(np.array(image.convert("RGB"), dtype=np.float32) / 255.0).unsqueeze(
            0
        )


def cleanup(options):
    if options.get("clear_allocator", False):
        gc.collect()
        mm.soft_empty_cache()


def parse_selection(text, saved):
    """'all' (or empty) is every saved shot; '1,3-5' lists shots and ranges."""
    text = (text or "").strip().lower()
    if text in ("", "all"):
        if not saved:
            raise ValueError("This run has no saved takes yet.")
        return list(saved)
    picked = set()
    for part in text.split(","):
        part = part.strip()
        match = re.fullmatch(r"(\d+)\s*-\s*(\d+)", part)
        if match:
            first, last = int(match[1]), int(match[2])
            if first < 1 or last < first:
                raise ValueError(f"Shot range {part!r} must count up from 1.")
            picked.update(range(first, last + 1))
        elif part.isdigit() and int(part) >= 1:
            picked.add(int(part))
        else:
            raise ValueError(
                f'Shot selection {text!r}: use "all", or shots and ranges such as "1,3-5".'
            )
    return sorted(picked)


def shot_stem(directory, index):
    """In a studio run a file carries the shot's id, as the registry names a generated take."""
    if directory.parent.name == "runs" and directory.parent.parent.parent.name == "shots":
        return f"{directory.parent.parent.name.split('-')[0]}-Take{index:03d}"
    return f"shot_{index:04d}"


def clip_files(directory, index):
    # Runs from before the shot naming hold clip_ files.
    return sorted(
        path
        for stem in (shot_stem(directory, index), f"clip_{index:04d}")
        for pattern in (".*", "_*")
        for path in directory.glob(f"{stem}{pattern}")
    )


def move_to_rejected(directory, paths, label):
    """Rejected files are moved, never deleted, so a reroll or replace can be undone by hand."""
    destination = directory / "_rejected" / f"{timestamp()}-{label}"
    moved = []
    for path in paths:
        if path.exists():
            destination.mkdir(parents=True, exist_ok=True)
            shutil.move(str(path), str(destination / path.name))
            moved.append(path.name)
    return destination if moved else None


def latest_suffix(manifest, indices):
    """The newest enhancement among the selected shots, which every one of them must carry."""
    newest = None
    for index in indices:
        enhancements = manifest["clips"][str(index)].get("enhancements", {})
        for order, (suffix, record) in enumerate(enhancements.items()):
            key = (record.get("created", ""), order)
            if newest is None or key > newest[0]:
                newest = (key, suffix)
    return newest[1] if newest else None


def run_status(run):
    """What the frontend shows about a run: saved shots, their prompts and enhancement suffixes."""
    directory = run_path(run)
    if not directory.is_dir():
        return {"run": run, "exists": False, "clips": {}, "last_clip": 0, "suffixes": []}
    manifest = read_manifest(directory)
    clips: dict[int, dict] = {}
    suffixes: list[str] = []
    for index in saved_indices(manifest):
        record = manifest["clips"][str(index)]
        entry = {
            "prompt": record.get("prompt", ""),
            "text": record.get("text"),
            "seed": record.get("seed"),
            "seed_offset": record.get("seed_offset", 0),
            "negative": record.get("negative", ""),
            "seconds": record.get("seconds", 0),
            "frames": record.get("frames"),
            "latent": bool(record.get("latent")),
            "enhancements": list(record.get("enhancements", {})),
        }
        # Each beat of a take shows as its own shot, so the prompt boxes round-trip.
        for beat in record.get("take", {}).get("beats", []):
            clips[beat["index"]] = {
                **entry,
                "prompt": beat["prompt"],
                "text": beat["text"],
                "seed_offset": beat["seed_offset"],
                "negative": beat.get("negative", ""),
                "seconds": beat["seconds"],
                "take": index,
            }
        if "take" not in record:
            clips[index] = entry
        suffixes += [s for s in record.get("enhancements", {}) if s not in suffixes]
    return {
        "run": run,
        "exists": True,
        "clips": clips,
        "last_clip": max(clips, default=0),
        "suffixes": suffixes,
        "latest_suffix": latest_suffix(manifest, saved_indices(manifest)) if clips else None,
        "prompt_set": manifest.get("prompt_set"),
    }
