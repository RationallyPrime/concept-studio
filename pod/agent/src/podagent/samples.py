"""The sample grid of a training run: which picture was drawn at which step for which prompt.

Trainers write sample pictures and checkpoints into the run's output directory under their own
file names. This module reads those names back into rows (one per sampled or saved step, step 0
being the untrained model) and columns (one per sample prompt, in the order the run was given
them), so a client can show the same prompt and seed down a column.

Nothing here guesses. A step the run should have sampled but has no picture for is a cell with
no path; a row whose checkpoint the trainer has already pruned has no checkpoint. A kept
checkpoint is a copy under ``output/_kept/``, outside the names any trainer prunes.
"""

from __future__ import annotations

import filecmp
import json
import os
import re
import shutil
import stat
import struct
import threading
import uuid
from pathlib import Path
from typing import Any

from pydantic import BaseModel

from .artifacts import KEPT_DIR, _check_relative, _real_file, output_root
from .errors import NotFound, Validation

SAMPLE_DIRS = frozenset({"sample", "samples"})  # musubi writes ``sample`` until training ends
SAMPLE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp", ".mp4"})
_MAX_HEADER = 32 << 20
_KEEPING = threading.Lock()
_TOOLKIT_SAMPLE = re.compile(r"\d+__(\d{9})_(\d{1,3})")
_LTX_SAMPLE = re.compile(r"step_(\d{6,9})_([1-9]\d{0,2})")
_MUSUBI_SAMPLE = re.compile(r"(e000000|\d{6,9})_(\d{2,3})_\d{14}(?:_\d+)?(?:_000)?")
# ``<run>_000000250`` (ai-toolkit), ``<run>-step00000100`` (musubi), ``step_000250`` (LTX).
_CHECKPOINT = re.compile(r"(?:_|-step|^step_)(\d{4,9})$")


class SampleCell(BaseModel):
    prompt: int
    path: str | None  # relative to the run's output directory; None where no picture exists


class SampleRow(BaseModel):
    step: int
    base: bool  # the untrained model, before any training step
    checkpoint: str | None
    kept: bool
    cells: list[SampleCell]


class SampleGrid(BaseModel):
    run_id: str
    prompts: list[str]
    seed: int | None
    sample_every: int
    rows: list[SampleRow]


def _configured_steps(run_dir: Path) -> int | None:
    try:
        steps = json.loads((run_dir / "run.json").read_text()).get("steps")
    except (OSError, ValueError, AttributeError):
        return None
    return steps if isinstance(steps, int) else None


def _sample_position(run_id: str, stem: str) -> tuple[int, int] | None:
    """Trainer filenames to step and zero-based prompt. Musubi's e000000 is its baseline."""
    if match := _TOOLKIT_SAMPLE.fullmatch(stem):
        return int(match[1]), int(match[2])
    if match := _LTX_SAMPLE.fullmatch(stem):
        return int(match[1]), int(match[2]) - 1
    prefix = run_id + "_"
    if stem.startswith(prefix) and (match := _MUSUBI_SAMPLE.fullmatch(stem[len(prefix) :])):
        return (0 if match[1] == "e000000" else int(match[1])), int(match[2])
    return None


def _native_sampling(run_dir: Path) -> dict[str, Any] | None:
    """What the trainer was actually told to sample, after the run's recipe overrides.

    AI Toolkit's launcher saves the effective config beside the run; a request's top-level
    prompts, interval and seed can be overridden on the way there, so that file wins.
    """
    try:
        process = json.loads((run_dir / "native-config.json").read_text())["config"]["process"][0]
        sample = process["sample"]
        train = process.get("train", {})
        prompts = sample.get("prompts", [])
        if "samples" in sample:
            prompts = [
                item["prompt"] for item in sample["samples"] if item.get("prompt") is not None
            ]
        return {
            "sample_prompts": [] if train.get("disable_sampling") else prompts,
            "sample_every": sample.get("sample_every", 0),
            "sample_start_step": sample.get("sample_start_step", 0),
            "skip_first_sample": train.get("skip_first_sample", False),
            "seed": sample.get("seed"),
        }
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError):
        return _ltx_sampling(run_dir)


def _ltx_sampling(run_dir: Path) -> dict[str, Any] | None:
    """The LTX trainer's own validation settings, from the config its launcher saved."""
    try:
        text = (run_dir / "config.yaml").read_text()
        try:
            import yaml

            try:
                validation = yaml.safe_load(text)["validation"]
            except yaml.YAMLError:
                return None
        except ImportError:
            validation = json.loads(text)["validation"]
        interval = validation.get("interval")
        prompts = validation.get("prompts", [])
        if validation.get("samples"):
            prompts = [item["prompt"] for item in validation["samples"]]
        return {
            "sample_prompts": prompts if interval else [],
            "sample_every": interval or 0,
            "skip_first_sample": validation.get("skip_initial_validation", False),
            "seed": validation.get("seed"),
        }
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None


def _complete(path: Path) -> bool:
    """Whether ``path`` is a whole safetensors file: its header's tensors end where it ends."""
    try:
        size = path.stat().st_size
        with path.open("rb") as file:
            (length,) = struct.unpack("<Q", file.read(8))
            if length > min(_MAX_HEADER, size):
                return False
            header = json.loads(file.read(length))
        ends = [v["data_offsets"][1] for k, v in header.items() if k != "__metadata__"]
        return bool(ends) and 8 + length + max(ends) == size
    except (OSError, ValueError, KeyError, IndexError, TypeError, AttributeError, struct.error):
        return False


def _plain_files(root: Path) -> list[Path]:
    found = []
    for here, dirnames, filenames in os.walk(root, followlinks=False):
        # AI Toolkit writes to samples/.tmp before publishing each complete picture.
        dirnames[:] = sorted(name for name in dirnames if not name.startswith("."))
        for name in sorted(filenames):
            if name.startswith("."):
                continue
            path = Path(here) / name
            try:
                regular = stat.S_ISREG(path.lstat().st_mode)
            except OSError:
                continue  # pruned or renamed by the trainer since the folder was listed
            if regular:
                found.append(path)
    return found


def sample_grid(run_id: str, run_dir: Path) -> SampleGrid:
    config_path = run_dir / "run.json"
    config = json.loads(config_path.read_text()) if config_path.is_file() else {}
    sampling = _native_sampling(run_dir) or config
    listed = sampling.get("sample_prompts", [])
    prompts = [text for text in listed if isinstance(text, str)] if isinstance(listed, list) else []
    every = sampling.get("sample_every", 0)
    every = every if type(every) is int and every > 0 and prompts else 0
    start = sampling.get("sample_start_step", 0)
    start = start if type(start) is int else 0
    seed = sampling.get("seed")
    seed = seed if type(seed) is int else None
    steps = config.get("steps") if isinstance(config.get("steps"), int) else None

    root = output_root(run_dir)
    samples: dict[int, dict[int, str]] = {}
    checkpoints: dict[int, str] = {}
    kept: dict[int, str] = {}

    def step_of(stem: str) -> int | None:
        # The trainer's final file is named for the run alone, whatever digits the run id ends in.
        if stem == run_id:
            return final_step
        rest = stem[len(run_id) :] if stem.startswith(run_id) else stem
        match = _CHECKPOINT.search(rest)
        return int(match.group(1)) if match else None

    files = [(path, path.relative_to(root)) for path in _plain_files(root)] if root else []
    # The file named for the run alone says in its header which step it holds; the run's
    # configured length is only a fallback, because a Resume to a longer run changes it.
    final_step = next(
        (
            saved_step(path)
            for path, rel in files
            if path.name == f"{run_id}.safetensors" and rel.parts[0] != KEPT_DIR
        ),
        None,
    )
    if final_step is None:
        final_step = steps
    for path, relative in files:
        if path.suffix == ".safetensors":
            step = step_of(path.stem)
            if step is not None:
                found = kept if relative.parts[0] == KEPT_DIR else checkpoints
                found.setdefault(step, relative.as_posix())
        elif relative.parts[0] == KEPT_DIR:
            continue
        elif (
            path.suffix.lower() in SAMPLE_SUFFIXES
            and relative.parent.name in SAMPLE_DIRS
            and (position := _sample_position(run_id, path.stem))
        ):
            step, column = position
            samples.setdefault(step, {})[column] = relative.as_posix()

    reached = max([0, *samples, *checkpoints, *kept])
    expected: set[int] = set()
    if every:
        expected = {step for step in range(every, reached + 1, every) if step >= start}
        if not sampling.get("skip_first_sample"):
            expected.add(0)
    columns = max([len(prompts), *(max(row) + 1 for row in samples.values())])
    rows = [
        SampleRow(
            step=step,
            base=step == 0,
            # Once the trainer has pruned its own copy, the kept copy is the checkpoint.
            checkpoint=checkpoints.get(step, kept.get(step)),
            kept=step in kept,
            cells=[
                SampleCell(prompt=index, path=samples.get(step, {}).get(index))
                for index in range(columns)
            ],
        )
        for step in sorted(expected | set(samples) | set(checkpoints) | set(kept))
    ]
    return SampleGrid(run_id=run_id, prompts=prompts, seed=seed, sample_every=every, rows=rows)


def saved_step(path: Path) -> int | None:
    """The training step a checkpoint's own header records, when its trainer wrote one."""
    try:
        with path.open("rb") as file:
            (length,) = struct.unpack("<Q", file.read(8))
            if length > _MAX_HEADER:
                return None
            meta = json.loads(file.read(length)).get("__metadata__", {})
        info = meta.get("training_info")  # AI Toolkit: a JSON object with the step
        step = json.loads(info).get("step") if isinstance(info, str) else meta.get("ss_steps")
        return int(step)
    except (OSError, ValueError, TypeError, AttributeError, struct.error):
        return None


def keep_checkpoint(run_id: str, run_dir: Path, relative: str) -> str:
    """Copy checkpoint ``relative`` under ``output/_kept/``; its path there is returned.

    A copy, not a link: a link would change the original's inode times, which AI Toolkit and
    the agent order checkpoints by, and so could change which checkpoint a Resume starts from.
    A file without a step in its name is kept under the step it was saved at, so a later Resume
    to a longer run does not move it.
    """
    parts = _check_relative(relative, "output directory")
    missing = NotFound(f"no checkpoint {relative!r} in the output of run {run_id!r}")
    root = output_root(run_dir)
    source = _real_file(root, parts, missing)
    if source.suffix != ".safetensors" or root is None:
        raise Validation(
            "Only a saved checkpoint of this run can be kept.",
            detail={"field": "path", "value": relative},
        )
    if parts[0] == KEPT_DIR:
        return relative  # already the kept copy
    folder = root / KEPT_DIR
    if folder.is_symlink():
        raise missing
    folder.mkdir(exist_ok=True)
    clash = Validation(
        "Another checkpoint with this name is already kept.",
        detail={"field": "path", "value": relative},
    )
    # One keep at a time: a retry during a large copy waits, then finds the checkpoint kept.
    with _KEEPING:
        numbered = source.stem != run_id
        if numbered and (folder / source.name).exists():
            if not filecmp.cmp(source, folder / source.name, shallow=False):
                raise clash
            return (folder / source.name).relative_to(root).as_posix()
        # The trainer may still be writing this file: keep only bytes that did not change
        # while they were copied and that make a whole checkpoint.
        arriving = folder / f".{source.name}.{uuid.uuid4().hex}.part"
        try:
            before = source.stat()
            shutil.copyfile(source, arriving)
            after = source.stat()
            same = (before.st_size, before.st_mtime_ns) == (after.st_size, after.st_mtime_ns)
            if not same or not _complete(arriving):
                raise Validation(
                    "That checkpoint is still being written. Keep it again in a moment.",
                    detail={"field": "path", "value": relative},
                )
            # A file named for the run alone is kept under the step its copied bytes record, so
            # the name and the weights describe the same save even if the trainer has since
            # overwritten the original.
            name = source.name
            if not numbered:
                step = saved_step(arriving)
                if step is None:
                    step = _configured_steps(run_dir)
                if step is not None:
                    name = f"{run_id}_{step:09d}.safetensors"
            target = folder / name
            if target.exists():
                if not filecmp.cmp(arriving, target, shallow=False):
                    raise clash
            else:
                # The copy keeps the original's time, so exports that pick the newest weights
                # by time are not steered toward an older kept checkpoint.
                os.utime(arriving, ns=(after.st_atime_ns, after.st_mtime_ns))
                os.replace(arriving, target)
        finally:
            arriving.unlink(missing_ok=True)
    return target.relative_to(root).as_posix()
