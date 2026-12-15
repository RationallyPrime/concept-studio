#!/usr/bin/env python3
"""run.json -> LTX-2 preprocess + trainer config -> train, with log tee and loss scraping (POD-SPEC §4.3).

    launch_ltx.py --config /workspace/runs/<id>/run.json [--dry-run] [--reprocess]

1. Validate run.json: an own copy of the RunConfig rules of POD-SPEC §4.1 (no podagent import).
   ``dataset.path`` must be an existing directory under ``<PODAGENT_WORKSPACE>/datasets``.
   ``regularization``, ``repa`` and the ``TRAINER_SETTINGS`` belong to the AI Toolkit trainer;
   this wrapper refuses them.
2. Prepare the Hub model when ``base_model`` names a supported source (see "Model files"); a
   failure exits ``EXIT_MODEL_PREPARATION`` (69) before any run file is written. Skipped by
   ``--dry-run``.
3. Write ``<run>/dataset.json`` (one ``{"caption", "media_path"}`` per captioned image or video
   in the dataset folder; media without a ``<stem>.<caption_ext>`` sidecar is skipped and
   counted) and ``<run>/config.yaml`` (the LTX-2 trainer config, ``extra`` deep-merged last).
   ``--dry-run`` stops here with exit 0.
4. Preprocess: ``python <LTX>/scripts/process_dataset.py <run>/dataset.json --resolution-buckets
   <max>x<max>x1 ... --model-path <model.model_path> --text-encoder-path
   <model.text_encoder_path> --output-dir <run>/preprocessed``, skipped when ``preprocessed/``
   is already populated unless ``--reprocess``. A nonzero exit ends the run with that code. The
   model arguments are read back from the merged ``model`` block of the config (``model_args``),
   so whatever ``extra.model`` changes, the preprocessor and the trainer load the same files.
5. Train: ``python <LTX>/scripts/train.py <run>/config.yaml`` (VERIFY), output tee'd to stdout
   (the agent points it at ``<run>/trainer.log``; ``\\r`` redraws become lines) and scraped for
   ``loss`` / ``lr`` / ``step`` into ``<run>/tensorboard/`` as ``scraped/loss`` and
   ``scraped/lr`` through ``torch.utils.tensorboard.SummaryWriter`` when importable.
6. On exit 0 with ``hub.push_on_finish``, run the sibling ``push_lora.py`` (agent venv).
7. Exit with the trainer's code; when the trainer succeeded but the push did not, with the
   push's code, so a nonzero exit always means something did not land.

Exit codes of the wrapper itself: ``2`` invalid run config (nothing written), ``69`` model
preparation failed (Hub unreachable, gated, licence not accepted, disk full; nothing written).
Any other code is the preprocessor's, the trainer's or the push's.

The run directory is the directory holding run.json. ``extra`` merges into the config document
root (``{"optimization": {"optimizer_type": "adamw"}}``); mappings merge recursively, lists and
scalars are replaced. Inside the ``model`` block a ``null`` in ``extra`` removes the key (the
trainer config forbids unknown keys, so a key the wrapper writes and the user does not want
must be deletable). ``extra.preprocess`` is not a trainer key: ``{"resolution_buckets":
"768x768x49", "args": ["--decode"]}`` overrides the preprocessing bucket (needed for video
datasets; the default ``<max>x<max>x1`` is for stills; several buckets separate with ``;``)
and appends allowlisted arguments to the preprocess command. Paths, columns and device
remain fixed by the wrapper; switches take no value and numeric options use --flag=value.

Model files. ``base_model`` naming one of ``LTX_HUB_SOURCES`` (``Lightricks/LTX-2.3``,
``Lightricks/LTX-2.5``, and ``Lightricks/LTX-2`` for older runs) automatically prepares its files in
``<workspace>/models/<dir>`` before preprocessing, from the Hub revisions pinned in the shared rule
file, never a moving main branch. A unified checkpoint (LTX-2.3, LTX-2) gets the Gemma root as
its text encoder; the split LTX-2.5 pack gets its packed text encoder and both VAEs as paths.
The dry run only writes those planned paths and downloads nothing. Alternatively, ``base_model`` may be
a checkpoint ``.safetensors`` under the workspace (``/workspace/models/...``) and becomes
``model.model_path``; the Gemma text encoder is a second path the RunConfig has no field for,
so it comes from ``extra.model.text_encoder_path`` (a directory for a unified checkpoint, a
packed ``.safetensors`` for a split pack) and is required. ``extra.model.video_vae_path`` /
``audio_vae_path`` are passed to both phases too when set (split packs). ``extra`` cannot take
the trainer out of the workspace: after the merge, ``output_dir``, ``data.preprocessed_data_root``
and every ``model.*_path`` (plus ``model.load_checkpoint`` when set) must resolve under
``PODAGENT_WORKSPACE`` (or the run directory) (``check_native_paths``); otherwise exit 2.

Checked against ``Lightricks/LTX-2`` at the commit ``images/Dockerfile.ltx`` pins
(``packages/ltx-trainer``: ``scripts/process_dataset.py`` options, ``src/ltx_trainer/config.py``
keys): the preprocess flags, the config keys written here and the ``media_path`` column (the
legacy alias of ``video``). What still carries ``# VERIFY`` (POD-SPEC §4.2) has not run on a
pod: where checkpoints land, that a 1-frame bucket trains from stills, the resume semantics.
Resume: when ``<run>/output`` already holds a ``*.safetensors`` checkpoint, the newest one
becomes ``model.load_checkpoint`` (the trainer restores the saved training state unless
``checkpoints.no_resume``; ``extra.model.load_checkpoint`` overrides).

Environment: ``PODAGENT_WORKSPACE`` (default ``/workspace``), ``LTX_TRAINER_DIR`` (default
``/opt/ltx-2``), ``LTX_PREPROCESS_SCRIPT`` / ``LTX_TRAIN_SCRIPT`` (override the two script
paths), ``POD_AGENT_PYTHON`` (interpreter for push_lora.py; default
``/opt/venvs/agent/bin/python``, else this interpreter), ``HF_TOKEN`` (or ``hf_token`` in
run.json, passed to children through the environment only).

Standard library only at import time; PyYAML writes config.yaml when importable, else the small
emitter in sibling ``launch_common.py`` does. The LTX rules shared with the agent (preprocess
allowlist, pinned Hub source) are read at import from ``../agent/src/podagent/ltx_rules.py`` with
runpy, the same relative layout the image recreates under ``/opt/pod``; a missing copy therefore
fails ``--help``, which the image build runs. Shared RunConfig validation, YAML writing, log tee,
scraping and Hub finish live in ``launch_common.py``, loaded by path with
``importlib.util.spec_from_file_location`` so ``python -I`` stays self-contained.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import math
import os
import runpy
import shlex
import subprocess
import sys
from fractions import Fraction
from itertools import pairwise
from pathlib import Path
from types import ModuleType
from typing import Any

SCRIPT_NAME = "launch_ltx"


def _load_common() -> ModuleType:
    path = Path(__file__).resolve().with_name("launch_common.py")
    key = f"_concept_studio_launch_common:{path}"
    cached = sys.modules.get(key)
    if cached is not None:
        if path.is_file():
            return cached
        sys.modules.pop(key, None)
    spec = importlib.util.spec_from_file_location("launch_common", path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    sys.modules[key] = module
    return module


common = _load_common()
ConfigError = common.ConfigError
workspace_root = common.workspace_root


def say(message: str) -> None:
    """One line from the wrapper itself, on stdout like the trainer's output."""
    common.say(SCRIPT_NAME, message)


def validate_run_config(
    raw: Any, workspace: Path | None = None, *, allow_missing_dataset: bool = False
) -> dict[str, Any]:
    """Validate a decoded run.json for LTX-2."""
    return common.validate_run_config(
        raw, workspace, allow_missing_dataset=allow_missing_dataset, allow_augmentation=False
    )


LTX_DIR_ENV = "LTX_TRAINER_DIR"
DEFAULT_LTX_DIR = "/opt/ltx-2"
LTX_PREPROCESS_ENV = "LTX_PREPROCESS_SCRIPT"
LTX_TRAIN_ENV = "LTX_TRAIN_SCRIPT"
MEDIA_SUFFIXES = frozenset(
    {
        ".png",
        ".jpg",
        ".jpeg",
        ".webp",
        ".bmp",
        ".tif",
        ".tiff",
        ".mp4",
        ".mov",
        ".m4v",
        ".webm",
        ".mkv",
    }
)
VIDEO_SUFFIXES = frozenset({".mp4", ".mov", ".m4v", ".webm", ".mkv"})
PREPROCESS_KEY = "preprocess"  # the one `extra` key that is not a trainer config key
LTX_TRAINER_SETTINGS = "AI Toolkit settings; set the LTX trainer's own through extra"
# model.<key> -> process_dataset.py flag. The preprocessor loads the same files as the trainer
# (text embeddings and latents), so both phases read them from the merged `model` block.
MODEL_PATH_FLAGS = (
    ("model_path", "--model-path", True),
    ("text_encoder_path", "--text-encoder-path", True),
    ("video_vae_path", "--video-vae-path", False),
    ("audio_vae_path", "--audio-vae-path", False),
)
TEXT_ENCODER_HINT = (
    "LTX-2 needs the Gemma text encoder as a second path (a directory for a unified checkpoint, "
    "a packed .safetensors for a split pack); set extra.model.text_encoder_path"
)
# One rule file for the API and this isolated wrapper (python -I: no podagent import).
SHARED_RULES = Path(__file__).resolve().parents[1] / "agent" / "src" / "podagent" / "ltx_rules.py"
_RULES = runpy.run_path(str(SHARED_RULES))
LTX_HUB_SOURCES: dict[str, dict[str, Any]] = _RULES["LTX_HUB_SOURCES"]
EXIT_MODEL_PREPARATION = 69  # sysexits EX_UNAVAILABLE: the model source could not be prepared


def resolve_hub_model(cfg: dict[str, Any]) -> dict[str, Any]:
    """Map a supported Hub source to fixed workspace paths; this step performs no I/O."""
    if cfg["base_model"].startswith("/"):
        return cfg
    source = LTX_HUB_SOURCES.get(cfg["base_model"])
    if source is None:
        raise ConfigError(
            "base_model: automatic LTX preparation supports "
            + ", ".join(LTX_HUB_SOURCES)
            + "; otherwise provide local checkpoint and text encoder paths under the workspace"
        )
    model_dir = workspace_root() / "models" / source["dir"]
    paths = {key: str(model_dir / name) for key, name in source["model"].items()}
    extra_model = cfg["extra"].get("model", {})
    if not isinstance(extra_model, dict):
        raise ConfigError("extra.model: must be a mapping")
    return common.deep_merge(
        cfg,
        {
            "base_model": paths.pop("model_path"),
            "extra": {"model": {**paths, **extra_model}},
        },
    )


def hub_source_label(model: str) -> str:
    """``repo@revision`` of each download a Hub source makes, for log lines."""
    return ", ".join(f"{repo}@{rev[:12]}" for repo, rev, _ in LTX_HUB_SOURCES[model]["downloads"])


def download_hub_model(cfg: dict[str, Any]) -> None:
    """Prepare the source's files at the already-validated paths."""
    source = LTX_HUB_SOURCES.get(cfg["base_model"])
    if source is None:
        return
    from huggingface_hub import snapshot_download

    model_dir = workspace_root() / "models" / source["dir"]
    say(
        f"preparing {cfg['base_model']} ({hub_source_label(cfg['base_model'])}) in {model_dir}; "
        "existing files are reused"
    )
    for repo, revision, patterns in source["downloads"]:
        snapshot_download(
            repo_id=repo,
            revision=revision,
            local_dir=str(model_dir),
            allow_patterns=list(patterns),
            token=cfg.get("hf_token") or os.environ.get("HF_TOKEN"),
        )


YAML_HEADER = (
    "# LTX-2 trainer config written by launch_ltx.py from run.json (POD-SPEC §4.3).\n"
    '# Regenerated at every start; put overrides in run.json "extra", not here.\n'
    "# Keys follow packages/ltx-trainer/src/ltx_trainer/config.py at the pinned LTX-2 commit;\n"
    "# what launch_ltx.py still marks VERIFY has not been exercised on a pod.\n"
)


def ltx_root() -> Path:
    return Path(os.environ.get(LTX_DIR_ENV) or DEFAULT_LTX_DIR)


def preprocess_script() -> Path:
    override = os.environ.get(LTX_PREPROCESS_ENV)
    # VERIFY: location and name of the preprocessing entrypoint in Lightricks/LTX-2
    return Path(override) if override else ltx_root() / "scripts" / "process_dataset.py"


def train_script() -> Path:
    override = os.environ.get(LTX_TRAIN_ENV)
    # VERIFY: location and name of the training entrypoint in Lightricks/LTX-2
    return Path(override) if override else ltx_root() / "scripts" / "train.py"


def build_dataset_entries(dataset_dir: Path, caption_ext: str) -> tuple[list[dict[str, str]], int]:
    """``(entries, skipped)``: one entry per media file with a non-empty caption sidecar."""
    rules = runpy.run_path(str(Path(__file__).with_name("training_transforms.py")))
    try:
        rules["reject_unsupported_masks"](dataset_dir, "LTX")
    except ValueError as error:
        raise ConfigError(str(error)) from error
    entries: list[dict[str, str]] = []
    skipped = 0
    for media in sorted(p for p in dataset_dir.rglob("*") if p.is_file()):
        if media.suffix.lower() not in MEDIA_SUFFIXES:
            continue
        sidecar = media.with_suffix("." + caption_ext)
        caption = sidecar.read_text(encoding="utf-8").strip() if sidecar.is_file() else ""
        if not caption:
            skipped += 1
            continue
        # `caption` is the preprocessor's caption column; `media_path` its legacy alias of the
        # `video` column (stills go through the same column with a 1-frame bucket; VERIFY on a pod)
        entries.append({"caption": caption, "media_path": str(media)})
    return entries, skipped


def preprocess_options(cfg: dict[str, Any]) -> tuple[str, list[str]]:
    """Use the same stdlib-only validator as the API, including under ``python -I``."""
    try:
        return _RULES["preprocess_options"](
            cfg["extra"].get(PREPROCESS_KEY), max(cfg["resolution"])
        )
    except ValueError as error:
        raise ConfigError(str(error)) from error


def explicit_bucket(cfg: dict[str, Any]) -> bool:
    options = cfg["extra"].get(PREPROCESS_KEY)
    return isinstance(options, dict) and options.get("resolution_buckets") is not None


def buckets_from_media(cfg: dict[str, Any]) -> bool:
    options = cfg["extra"].get(PREPROCESS_KEY)
    return isinstance(options, dict) and options.get("buckets_from_media", False)


def check_constant_frame_timing(probe: dict[str, Any], count: int, media: Path) -> None:
    """Pinned read_video discards PTS and uses average_rate: accept only matching CFR input."""
    try:
        stream = probe["streams"][0]
        fps = float(Fraction(stream["avg_frame_rate"]))
        tick = float(Fraction(stream["time_base"]))
        duration = float(stream["duration"])
        timestamps = [float(frame["best_effort_timestamp_time"]) for frame in probe["frames"]]
        if (
            fps <= 0
            or tick <= 0
            or not math.isfinite(duration)
            or duration <= 0
            or len(timestamps) != count
            or not all(map(math.isfinite, timestamps))
        ):
            raise ValueError("incomplete timing")
    except (ValueError, KeyError, IndexError, TypeError, ZeroDivisionError):
        raise ConfigError(
            f"Cannot validate complete frame timing in approved clip {media.name}"
        ) from None
    tolerance = max(2 * tick, 0.00001)  # container timestamp rounding, not a retiming allowance
    intervals = [right - left for left, right in pairwise(timestamps)]
    intervals.append(duration - (timestamps[-1] - timestamps[0]))
    if any(interval <= 0 or abs(interval - 1 / fps) > tolerance for interval in intervals):
        raise ConfigError(
            f"Approved clip {media.name} has variable frame timing. LTX training supports constant-rate "
            "segments only. Select a constant-rate portion or a constant-rate source in Images; "
            "the app and trainer do not silently retime footage."
        )


def check_video_lengths(entries: list[dict[str, str]], cfg: dict[str, Any]) -> None:
    """Require the pinned preprocessor to consume the entire approved clip.

    Its bucket choice minimizes aspect difference, then favors more frames and area,
    among buckets that fit. Any smaller winning bucket would silently truncate the clip.
    Temporal subsampling is not exposed by our preprocess allowlist (the default is 1).
    """
    buckets = [
        tuple(map(int, bucket.split("x"))) for bucket in preprocess_options(cfg)[0].split(";")
    ]
    derive = buckets_from_media(cfg)
    derived: set[tuple[int, int, int]] = set()
    for entry in entries:
        media = Path(entry["media_path"])
        if media.suffix.lower() not in VIDEO_SUFFIXES:
            size = max(cfg["resolution"])
            derived.add((size, size, 1))
            continue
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
            count, width, height = (
                int(stream[key]) for key in ("nb_read_frames", "width", "height")
            )
            if result.returncode != 0 or count < 1 or width < 1 or height < 1:
                raise ValueError("invalid video stream")
        except (ValueError, KeyError, IndexError, TypeError):
            raise ConfigError(f"Cannot count frames in approved clip {media.name}") from None
        if derive:
            if width % 32 or height % 32 or count < 9 or count > 257 or count % 8 != 1:
                raise ConfigError(
                    f"Approved clip {media.name} is {width}x{height} with {count} frames. "
                    "Approve its training segment in Images: dimensions must be multiples of 32 "
                    "and the frame count must be 8n+1 from 9 through 257."
                )
            check_constant_frame_timing(probe, count, media)
            derived.add((width, height, count))
            continue
        check_constant_frame_timing(probe, count, media)
        eligible = [bucket for bucket in buckets if bucket[2] <= count]
        chosen = min(
            eligible,
            key=lambda b: (
                abs(math.log(width / height) - math.log(b[0] / b[1])),
                -b[2],
                -b[0] * b[1],
            ),
            default=None,
        )
        if chosen is None or chosen[2] != count:
            sizes = sorted({b[2] for b in buckets if b[2] > 1})
            raise ConfigError(
                f"Approved clip {media.name} has {count} frames; its selected training bucket would "
                f"use {chosen[2] if chosen else 0}. Reselect a segment with exactly one configured "
                f"video frame count {sizes}, or set a matching bucket. Clips are never truncated."
            )
        if chosen[0] * height != chosen[1] * width:
            raise ConfigError(
                f"Approved clip {media.name} is {width}x{height}, but its training bucket is "
                f"{chosen[0]}x{chosen[1]}. Approve a fitted training segment in Images before "
                "captioning and publishing, or configure a bucket with the same aspect ratio. "
                "The trainer must not crop unseen content."
            )
    if derive:
        options = dict(cfg["extra"][PREPROCESS_KEY])
        options.pop("buckets_from_media")
        options["resolution_buckets"] = ";".join(
            f"{w}x{h}x{frames}" for w, h, frames in sorted(derived)
        )
        cfg["extra"][PREPROCESS_KEY] = options


def model_args(model: dict[str, Any]) -> list[str]:
    """The ``--model-path``/``--text-encoder-path`` (and VAE) flags for a checked ``model`` block.

    Read from the merged config document, never from ``base_model`` directly, so an
    ``extra.model`` override reaches the preprocessor as well as the trainer.
    """
    args: list[str] = []
    for key, flag, required in MODEL_PATH_FLAGS:
        value = model.get(key)
        if value is None:
            if required:
                raise ConfigError(f"model.{key}: required")
            continue
        args += [flag, str(value)]
    return args


def preprocess_argv(run_dir: Path, cfg: dict[str, Any]) -> list[str]:
    """``process_dataset.py <run>/dataset.json ...`` in this (the ltx) venv.

    The model flags come from the merged, checked ``model`` block (``build_native_config``).
    """
    bucket, extra_args = preprocess_options(cfg)
    model = build_native_config(cfg, run_dir)["model"]
    return [
        sys.executable,
        str(preprocess_script()),
        str(run_dir / "dataset.json"),
        "--resolution-buckets",
        bucket,
        "--caption-column",
        "caption",
        "--video-column",  # stills go through the same column (1-frame bucket; VERIFY on a pod)
        "media_path",
        *model_args(model),
        "--output-dir",
        str(run_dir / "preprocessed"),
        *extra_args,
    ]


def find_latest_checkpoint(output_dir: Path) -> Path | None:
    """The newest ``*.safetensors`` under ``output_dir`` by mtime, or None."""
    if not output_dir.is_dir():
        return None
    # output/_kept/ holds weight-only links the user protected from pruning; never a resume point.
    found = [
        p
        for p in output_dir.rglob("*.safetensors")
        if p.is_file() and p.relative_to(output_dir).parts[0] != "_kept"
    ]
    if not found:
        return None
    return max(found, key=lambda p: (p.stat().st_mtime_ns, str(p)))


def build_native_config(cfg: dict[str, Any], run_dir: Path) -> dict[str, Any]:
    """The LTX-2 trainer config for a validated run config: the mapping of POD-SPEC §4.3."""
    size = max(cfg["resolution"])
    sampling = cfg["sample_every"] > 0 and bool(cfg["sample_prompts"])
    resume = find_latest_checkpoint(run_dir / "output")
    document: dict[str, Any] = {
        "model": {
            # the checkpoint .safetensors (unified, or the transformer of a split pack); the
            # trainer accepts local files only, so check_native_paths refuses a Hub id
            "model_path": cfg["base_model"],
            # Gemma: a directory (unified) or packed .safetensors (split); no RunConfig field,
            # so extra.model.text_encoder_path has to supply it (required, checked below)
            "text_encoder_path": None,
            "training_mode": "lora",
            # a checkpoint file; the saved training state is restored unless
            # checkpoints.no_resume (VERIFY on a pod that the step counter continues)
            "load_checkpoint": str(resume) if resume else None,
        },
        "lora": {"rank": cfg["rank"], "alpha": cfg["alpha"]},
        "optimization": {
            "learning_rate": cfg["learning_rate"],
            "steps": cfg["steps"],
            "batch_size": cfg["batch_size"],
            "gradient_accumulation_steps": cfg["gradient_accumulation"],
            "enable_gradient_checkpointing": True,
        },
        "acceleration": {"mixed_precision_mode": "bf16"},
        "data": {"preprocessed_data_root": str(run_dir / "preprocessed")},
        "validation": {
            # `prompts` is the deprecated spelling the trainer still converts to `samples`
            "prompts": list(cfg["sample_prompts"]),
            "interval": cfg["sample_every"] if sampling else None,  # null disables validation
            "seed": cfg["seed"],
            "video_dims": [size, size, 1],  # [W, H, F]: W, H % 32 == 0; F % 8 == 1 (VERIFY F=1)
        },
        "checkpoints": {"interval": cfg["save_every"], "keep_last_n": 4},
        "seed": cfg["seed"],
        "output_dir": str(run_dir / "output"),  # VERIFY: where checkpoints and samples land;
        # VERIFY: whether the trainer logs to TensorBoard natively (and where); the scraper covers
        # <run>/tensorboard either way
    }
    extra = {k: v for k, v in cfg["extra"].items() if k != PREPROCESS_KEY}
    document = common.deep_merge(document, extra)
    prune_model_nulls(document, extra)
    check_native_paths(document, run_dir)
    return document


def prune_model_nulls(document: dict[str, Any], extra: dict[str, Any]) -> None:
    """A ``null`` under ``extra.model`` deletes that key from the merged ``model`` block.

    The trainer config forbids unknown keys, so a key the wrapper writes and a user does not
    want (say ``load_checkpoint``) must be removable, not just overridable. Only the ``model``
    block: elsewhere ``null`` is a value (``validation.interval: null`` disables validation).
    """
    overrides = extra.get("model")
    model = document.get("model")
    if not isinstance(overrides, dict) or not isinstance(model, dict):
        return
    for key, value in overrides.items():
        if value is None:
            model.pop(key, None)


def check_native_paths(document: dict[str, Any], run_dir: Path) -> None:
    """Every path the merged document hands the LTX-2 trainer must stay inside the workspace.

    ``extra`` merges last and may name anything, so the check runs on the final document:
    ``output_dir`` and ``data.preprocessed_data_root`` (written to), ``model.model_path`` and
    ``model.text_encoder_path`` (required: the trainer loads local files only, never a Hub id),
    ``model.video_vae_path`` / ``audio_vae_path`` and ``model.load_checkpoint`` (when set).
    Allowed roots: ``PODAGENT_WORKSPACE`` and the run directory. Raises ConfigError listing
    every violation.
    """
    roots = (workspace_root(), run_dir)
    errors: list[str] = []
    common.require_path(errors, "output_dir", document.get("output_dir"), roots)
    data = document.get("data")
    if not isinstance(data, dict):
        errors.append("data: must be a mapping")
    else:
        common.require_path(
            errors, "data.preprocessed_data_root", data.get("preprocessed_data_root"), roots
        )
    model = document.get("model")
    if not isinstance(model, dict):
        errors.append("model: must be a mapping")
    else:
        for key, _flag, required in MODEL_PATH_FLAGS:
            value = model.get(key)
            if value is None and not required:
                continue
            if key == "text_encoder_path" and value is None:
                errors.append(f"model.text_encoder_path: required; {TEXT_ENCODER_HINT}")
                continue
            if key == "model_path" and not common.is_under(value, roots):
                errors.append(
                    "model.model_path (base_model): LTX-2 loads local checkpoint files only, "
                    f"not Hub ids; must be an absolute path under {common.roots_text(roots)}, "
                    f"got {value!r}"
                )
                continue
            common.require_path(errors, f"model.{key}", value, roots)
        if model.get("load_checkpoint") is not None:
            common.require_path(
                errors, "model.load_checkpoint", model.get("load_checkpoint"), roots
            )
    if errors:
        raise ConfigError("; ".join(errors))


def trainer_argv(run_dir: Path, cfg: dict[str, Any]) -> list[str]:
    """``python <LTX>/scripts/train.py <run>/config.yaml`` in this (the ltx) venv."""
    del cfg  # the command does not depend on the config; tests replace this function
    return [sys.executable, str(train_script()), str(run_dir / "config.yaml")]  # VERIFY: CLI


def needs_preprocess(run_dir: Path, *, force: bool) -> bool:
    preprocessed = run_dir / "preprocessed"
    return force or not preprocessed.is_dir() or not any(preprocessed.iterdir())


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--config", required=True, help="path to run.json (its directory is the run)"
    )
    parser.add_argument(
        "--dry-run", action="store_true", help="write dataset.json and config.yaml, then exit"
    )
    parser.add_argument(
        "--reprocess", action="store_true", help="run preprocessing even if preprocessed/ exists"
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        run_dir, cfg = common.load_run(
            Path(args.config), script_name=SCRIPT_NAME, restore_missing_dataset=not args.dry_run
        )
        if cfg.get("initialization") is not None:
            raise ConfigError("External initial LoRA weights currently support AI Toolkit H3 only")
        if cfg.get("regularization") is not None or cfg.get("repa") is not None:
            raise ConfigError("regularization/repa are not available on the LTX trainer")
        settings = [key for key in common.TRAINER_SETTINGS if cfg.get(key) is not None]
        if settings:
            raise ConfigError(", ".join(settings) + ": " + LTX_TRAINER_SETTINGS)
        source_cfg = cfg
        cfg = resolve_hub_model(cfg)
        entries, skipped = build_dataset_entries(
            Path(cfg["dataset"]["path"]), cfg["dataset"]["caption_ext"]
        )
        if not entries:
            raise ConfigError(f"no captioned media in {cfg['dataset']['path']}")
        videos = sum(Path(e["media_path"]).suffix.lower() in VIDEO_SUFFIXES for e in entries)
        if videos:
            buckets = preprocess_options(cfg)[0].split(";")
            if not buckets_from_media(cfg) and (
                not explicit_bucket(cfg) or not any(int(b.split("x")[2]) > 1 for b in buckets)
            ):
                raise ConfigError(
                    "Video training needs an explicit extra.preprocess.resolution_buckets with "
                    "more than one frame (8n+1). The still-image bucket would discard motion."
                )
            if not args.dry_run:
                check_video_lengths(entries, cfg)
        native = build_native_config(cfg, run_dir)
        pre_cmd = preprocess_argv(run_dir, cfg)
    except (OSError, ValueError) as exc:
        say(f"invalid run config {args.config}: {exc}")
        return 2
    if not args.dry_run:
        # Before any run file exists: a failed download must not leave a run that looks prepared.
        try:
            download_hub_model(source_cfg)
        except Exception as error:
            status = getattr(getattr(error, "response", None), "status_code", None)
            detail = f" (HTTP {status})" if status is not None else ""
            reason = " ".join(str(error).split())[:300]
            say(
                f"model preparation failed for {hub_source_label(source_cfg['base_model'])}: "
                f"{type(error).__name__}{detail}" + (f": {reason}" if reason else "")
            )
            return EXIT_MODEL_PREPARATION
    dataset_json = run_dir / "dataset.json"
    dataset_json.write_text(
        json.dumps(entries, indent=2, ensure_ascii=False) + "\n", encoding="utf-8"
    )
    say(f"wrote {dataset_json}: {len(entries)} items, {skipped} without a caption skipped")
    config_yaml = run_dir / "config.yaml"
    common.write_yaml(config_yaml, native, YAML_HEADER)
    say(f"wrote {config_yaml}")
    cmd = trainer_argv(run_dir, cfg)
    say(f"preprocess command: {shlex.join(pre_cmd)}")
    say(f"trainer command: {shlex.join(cmd)}")
    if cfg["hub"] is not None and cfg["hub"]["push_on_finish"]:
        say(f"push on finish: {shlex.join(common.push_lora_argv(run_dir, cfg))}")
    if args.dry_run:
        say("dry run: nothing started")
        return 0
    if needs_preprocess(run_dir, force=args.reprocess):
        (run_dir / "preprocessed").mkdir(exist_ok=True)
        code = common.tee(pre_cmd, cwd=run_dir, env=common.child_env(cfg), out=sys.stdout)
        if code != 0:
            say(f"preprocessing exited with code {code}; trainer not started")
            return code
    else:
        say("preprocessed/ already populated; skipping preprocessing (--reprocess to redo)")
    checkpoints = Path(native["output_dir"]) / "checkpoints"
    with common.checkpoint_uploads(run_dir, cfg, "ltx", [checkpoints], cfg["run_id"]):
        code = common.run_trainer(cmd, run_dir, cfg, sys.stdout, script_name=SCRIPT_NAME)
    return common.finish(run_dir, cfg, code, sys.stdout, script_name=SCRIPT_NAME)


if __name__ == "__main__":
    sys.exit(main())
