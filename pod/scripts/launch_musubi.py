#!/usr/bin/env python3
"""run.json -> musubi-tuner dataset, caches and LoRA training, with log tee and loss scraping (POD-SPEC §4.3).

    launch_musubi.py --config /workspace/runs/<id>/run.json [--dry-run]

1. Validate run.json: an own copy of the RunConfig rules of POD-SPEC §4.1 (no podagent import).
   ``dataset.path`` must be an existing directory under ``<PODAGENT_WORKSPACE>/datasets``.
   ``base_model`` must be the ``model_ref`` of a musubi row in the model table: the row carries
   the architecture, the weight files and the recipe. ``regularization``, ``repa``,
   ``initialization`` and the ``TRAINER_SETTINGS`` belong to the AI Toolkit trainer, and
   musubi-tuner cannot continue a run (its step counter restarts on ``--resume``), so this wrapper
   refuses them and ``resume``. ``extra`` holds only ``args`` (``musubi_rules.py``).
2. Prepare the row's weight files (``trainer_options.weights``: ``dit``, ``vae``, ``text_encoder``
   and, when the run draws samples, ``sample_dit``), each from its pinned Hub revision into
   ``<workspace>/models/huggingface/<repo>/``; existing files are reused. A failure exits
   ``EXIT_MODEL_PREPARATION`` (69) before any run file is written. Skipped by ``--dry-run``.
3. Write ``<run>/dataset.jsonl`` (one ``{"image_path", "caption"}`` per captioned image; images
   without a ``<stem>.<caption_ext>`` sidecar are skipped and counted), ``<run>/dataset.toml``
   (one musubi dataset per resolution, bucketed, latents cached under ``<run>/cache/<resolution>``)
   and, when sampling, ``<run>/sample_prompts.txt``. ``--dry-run`` stops here with exit 0.
4. Cache latents and text-encoder outputs with ``<arch>_cache_latents.py`` and
   ``<arch>_cache_text_encoder_outputs.py`` (``--skip_existing``); a nonzero exit ends the run.
5. Train: ``python -m accelerate.commands.launch <arch>_train_network.py ...``: the row's
   ``trainer_options.args``, ``extra.args`` merged over them, then the flags this wrapper owns
   (weights, dataset, ``output_dir=<run>/output``, ``output_name=<run_id>``, TensorBoard in
   ``<run>/tensorboard``, length, learning rate, rank, alpha, seed, saving and sampling). Output is
   tee'd to stdout and musubi-tuner's ``avr_loss`` is scraped into ``<run>/tensorboard/`` as
   ``scraped/loss``. Samples are drawn on ``sample_dit`` with ``trainer_options.sample``
   (steps, CFG, and the flags sampling needs); musubi-tuner writes them to ``output/sample``, which
   is renamed ``output/samples`` when training ends, where the app and push_lora.py look.
6. On exit 0 with ``hub.push_on_finish``, run the sibling ``push_lora.py`` (agent venv).
7. Exit with the trainer's code; when the trainer succeeded but the push did not, with the
   push's code, so a nonzero exit always means something did not land.

Exit codes of the wrapper itself: ``2`` invalid run config (nothing written), ``69`` model
preparation failed (Hub unreachable, gated, licence not accepted, disk full; nothing written).
Any other code is a cache step's, the trainer's or the push's.

Checked against musubi-tuner at the commit ``images/Dockerfile.musubi`` pins: the script names, the
flags written here, the dataset config keys (``image_jsonl_file``, ``cache_directory``), the
checkpoint names (``<run_id>-step00000100.safetensors``, the last one ``<run_id>.safetensors``) and
the sample folder.

Environment: ``PODAGENT_WORKSPACE`` (default ``/workspace``), ``MUSUBI_TUNER_DIR`` (default
``/opt/musubi-tuner``), ``POD_AGENT_PYTHON`` (interpreter for push_lora.py; default
``/opt/venvs/agent/bin/python``, else this interpreter), ``HF_TOKEN`` (or ``hf_token`` in
run.json, passed to children through the environment only).

Standard library only at import time. The model table and the musubi rules shared with the agent
are read at import with runpy (``model_table.py`` beside this script,
``../agent/src/podagent/musubi_rules.py``), the layout the image recreates under ``/opt/pod``; a
missing copy therefore fails ``--help``, which the image build runs. Shared RunConfig validation,
log tee, scraping and Hub finish live in ``launch_common.py``, loaded by path with
``importlib.util.spec_from_file_location`` so ``python -I`` stays self-contained.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import runpy
import shlex
import sys
from pathlib import Path
from types import ModuleType
from typing import Any, TextIO

SCRIPT_NAME = "launch_musubi"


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


def say(message: str) -> None:
    """One line from the wrapper itself, on stdout like the trainer's output."""
    common.say(SCRIPT_NAME, message)


def validate_run_config(
    raw: Any, workspace: Path | None = None, *, allow_missing_dataset: bool = False
) -> dict[str, Any]:
    """Validate a decoded run.json for musubi-tuner."""
    return common.validate_run_config(
        raw, workspace, allow_missing_dataset=allow_missing_dataset, allow_augmentation=False
    )


MUSUBI_DIR_ENV = "MUSUBI_TUNER_DIR"
DEFAULT_MUSUBI_DIR = "/opt/musubi-tuner"
TRAINER = "musubi"
IMAGE_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp", ".bmp", ".avif"})
MUSUBI_TRAINER_SETTINGS = "AI Toolkit settings; set musubi-tuner's own flags through extra.args"
NO_RESUME = "musubi-tuner cannot continue a run (its step counter restarts); start a new run with more steps"
EXIT_MODEL_PREPARATION = 69  # sysexits EX_UNAVAILABLE: the model source could not be prepared
_TABLE = runpy.run_path(str(Path(__file__).with_name("model_table.py")))
SHARED_RULES = (
    Path(__file__).resolve().parents[1] / "agent" / "src" / "podagent" / "musubi_rules.py"
)
_RULES = runpy.run_path(str(SHARED_RULES))
check_extra = _RULES["check_extra"]
flag_argv = _RULES["flag_argv"]
# The text-encoder cache step's own batching: it encodes captions, not training batches.
TEXT_ENCODER_CACHE_ARGS = ("--batch_size", "4", "--num_workers", "2")


def musubi_root() -> Path:
    return Path(os.environ.get(MUSUBI_DIR_ENV) or DEFAULT_MUSUBI_DIR)


def musubi_script(arch: str, task: str) -> Path:
    """``<musubi>/src/musubi_tuner/<arch>_<task>.py``, e.g. ``krea2_train_network.py``."""
    return musubi_root() / "src" / "musubi_tuner" / f"{arch}_{task}.py"


def run_row(cfg: dict[str, Any]) -> dict[str, Any]:
    """The musubi row whose ``model_ref`` is run.json's ``base_model``; there is no custom model."""
    row = _TABLE["exact_row"](cfg["base_model"], TRAINER)
    if row is None:
        names = [r["model_ref"] for r in _TABLE["pair_rows"]() if r["trainer"] == TRAINER]
        raise ConfigError("base_model: musubi-tuner trains " + ", ".join(names) + " only")
    return row


def sampling(cfg: dict[str, Any]) -> bool:
    return cfg["sample_every"] > 0 and bool(cfg["sample_prompts"])


def check_musubi_run(cfg: dict[str, Any]) -> dict[str, Any]:
    """The refusals of this trainer; returns the model row."""
    if cfg.get("initialization") is not None:
        raise ConfigError("External initial LoRA weights currently support AI Toolkit H3 only")
    if cfg.get("regularization") is not None or cfg.get("repa") is not None:
        raise ConfigError("regularization/repa are not available on the musubi-tuner trainer")
    settings = [key for key in common.TRAINER_SETTINGS if cfg.get(key) is not None]
    if settings:
        raise ConfigError(", ".join(settings) + ": " + MUSUBI_TRAINER_SETTINGS)
    if cfg["resume"]:
        raise ConfigError(NO_RESUME)
    try:
        check_extra(cfg["extra"])
    except ValueError as error:
        raise ConfigError(str(error)) from None
    return run_row(cfg)


def weight_roles(cfg: dict[str, Any]) -> tuple[str, ...]:
    return ("dit", "vae", "text_encoder", *(("sample_dit",) if sampling(cfg) else ()))


def weight_path(spec: dict[str, Any]) -> Path:
    return common.workspace_root() / "models" / "huggingface" / spec["repo"] / spec["file"]


def weight_paths(
    cfg: dict[str, Any], row: dict[str, Any], roles: tuple[str, ...] | None = None
) -> dict[str, Path]:
    """Local path of each weight role (the run's roles unless ``roles`` names others)."""
    weights = row["trainer_options"]["weights"]
    return {role: weight_path(weights[role]) for role in roles or weight_roles(cfg)}


def source_label(roles: tuple[str, ...], row: dict[str, Any]) -> str:
    """``repo@revision:file`` of each download, for log lines."""
    weights = row["trainer_options"]["weights"]
    return ", ".join(
        f"{weights[r]['repo']}@{weights[r]['revision'][:12]}:{weights[r]['file']}" for r in roles
    )


def download_weights(
    cfg: dict[str, Any], row: dict[str, Any], roles: tuple[str, ...] | None = None
) -> None:
    """Fetch each weight file from its pinned revision; files already in place are reused.

    ``roles`` defaults to the run's own (``weight_roles``); comparison generation names its own.
    """
    from huggingface_hub import hf_hub_download

    weights = row["trainer_options"]["weights"]
    roles = roles or weight_roles(cfg)
    say(f"preparing {cfg['base_model']} ({source_label(roles, row)}); existing files are reused")
    for role in roles:
        spec = weights[role]
        hf_hub_download(
            repo_id=spec["repo"],
            filename=spec["file"],
            revision=spec["revision"],
            local_dir=str(common.workspace_root() / "models" / "huggingface" / spec["repo"]),
            token=cfg.get("hf_token") or os.environ.get("HF_TOKEN"),
        )


def build_dataset_entries(dataset_dir: Path, caption_ext: str) -> tuple[list[dict[str, str]], int]:
    """``(entries, skipped)``: one entry per image with a non-empty caption sidecar."""
    rules = runpy.run_path(str(Path(__file__).with_name("training_transforms.py")))
    try:
        rules["reject_unsupported_masks"](dataset_dir, "musubi-tuner")
    except ValueError as error:
        raise ConfigError(str(error)) from error
    entries: list[dict[str, str]] = []
    skipped = 0
    for image in sorted(p for p in dataset_dir.rglob("*") if p.is_file()):
        if image.suffix.lower() not in IMAGE_SUFFIXES:
            continue
        sidecar = image.with_suffix("." + caption_ext)
        caption = sidecar.read_text(encoding="utf-8").strip() if sidecar.is_file() else ""
        if not caption:
            skipped += 1
            continue
        entries.append({"image_path": str(image), "caption": caption})
    # musubi-tuner names each cached latent after its image's file name.
    stems = [Path(e["image_path"]).stem for e in entries]
    clashes = sorted({s for s in stems if stems.count(s) > 1})
    if clashes:
        raise ConfigError("images in different folders share a name: " + ", ".join(clashes[:5]))
    return entries, skipped


def toml_value(value: Any) -> str:
    """A TOML scalar or list; strings are JSON-escaped, which TOML basic strings accept."""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, list):
        return "[" + ", ".join(toml_value(v) for v in value) + "]"
    if isinstance(value, int | float):
        return repr(value)
    return json.dumps(str(value), ensure_ascii=False)


def dataset_toml(run_dir: Path, cfg: dict[str, Any]) -> str:
    """musubi-tuner's dataset config: one bucketed image dataset per training resolution."""
    lines = [
        "# musubi-tuner dataset config written by launch_musubi.py from run.json (POD-SPEC §4.3).",
        "[general]",
        f"batch_size = {toml_value(cfg['batch_size'])}",
        "enable_bucket = true",
        "bucket_no_upscale = false",
    ]
    for resolution in cfg["resolution"]:
        lines += [
            "",
            "[[datasets]]",
            f"image_jsonl_file = {toml_value(str(run_dir / 'dataset.jsonl'))}",
            f"resolution = {toml_value([resolution, resolution])}",
            f"cache_directory = {toml_value(str(run_dir / 'cache' / str(resolution)))}",
            "num_repeats = 1",
        ]
    return "\n".join(lines) + "\n"


def sample_lines(cfg: dict[str, Any], row: dict[str, Any]) -> list[str]:
    """One musubi-tuner prompt line per sample prompt: size, steps, CFG and a seed each."""
    sample = row["trainer_options"]["sample"]
    side = max(cfg["resolution"])
    lines = []
    for index, prompt in enumerate(cfg["sample_prompts"]):
        # `--` starts a musubi option inside the line; a prompt's own dashes must not.
        text = " ".join(prompt.replace("--", "-").split())
        lines.append(
            f"{text} --w {side} --h {side} --s {sample['steps']} --l {sample['cfg']:g}"
            f" --d {cfg['seed'] + index}"
        )
    return lines


def cache_argv(run_dir: Path, cfg: dict[str, Any], row: dict[str, Any]) -> list[list[str]]:
    arch = row["architecture"]["arch"]
    weights = weight_paths(cfg, row)
    config = str(run_dir / "dataset.toml")
    return [
        [
            sys.executable,
            str(musubi_script(arch, "cache_latents")),
            "--dataset_config", config,
            "--vae", str(weights["vae"]),
            "--skip_existing",
        ],
        [
            sys.executable,
            str(musubi_script(arch, "cache_text_encoder_outputs")),
            "--dataset_config", config,
            "--text_encoder", str(weights["text_encoder"]),
            *TEXT_ENCODER_CACHE_ARGS,
            "--skip_existing",
        ],
    ]  # fmt: skip


def train_args(run_dir: Path, cfg: dict[str, Any], row: dict[str, Any]) -> dict[str, Any]:
    """Every training flag in order: the row's, extra.args over them, then the wrapper's own."""
    recipe = row["recipe"]
    weights = weight_paths(cfg, row)
    args = {**row["trainer_options"]["args"], **cfg["extra"].get("args", {})}
    keep = recipe["checkpoints"]["keep"]
    args.update(
        {
            "dit": str(weights["dit"]),
            "vae": str(weights["vae"]),
            "text_encoder": str(weights["text_encoder"]),
            "dataset_config": str(run_dir / "dataset.toml"),
            "optimizer_type": args.get("optimizer_type", recipe["optimizer"]),
            "lr_scheduler": args.get("lr_scheduler", recipe["lr_scheduler"]),
            "learning_rate": f"{cfg['learning_rate']:g}",
            "network_dim": cfg["rank"],
            "network_alpha": cfg["alpha"],
            "gradient_accumulation_steps": cfg["gradient_accumulation"],
            "max_train_steps": cfg["steps"],
            "save_every_n_steps": cfg["save_every"],
            "save_last_n_steps": keep * cfg["save_every"] if keep else None,
            "seed": cfg["seed"],
            "output_dir": str(run_dir / "output"),
            "output_name": cfg["run_id"],
            "logging_dir": str(run_dir / "tensorboard"),
            "log_with": "tensorboard",
        }
    )
    if sampling(cfg):
        args.update(row["trainer_options"]["sample"].get("args", {}))
        args.update(
            {
                "turbo_dit": str(weights["sample_dit"]),
                "sample_prompts": str(run_dir / "sample_prompts.txt"),
                "sample_every_n_steps": cfg["sample_every"],
                "sample_at_first": True,
            }
        )
    return args


def trainer_argv(run_dir: Path, cfg: dict[str, Any], row: dict[str, Any]) -> list[str]:
    args = train_args(run_dir, cfg, row)
    return [
        sys.executable, "-m", "accelerate.commands.launch",
        "--num_cpu_threads_per_process", "1",
        "--mixed_precision", str(args.get("mixed_precision") or "no"),
        str(musubi_script(row["architecture"]["arch"], "train_network")),
        *flag_argv(args),
    ]  # fmt: skip


class MusubiLogScraper(common.LogScraper):
    """musubi-tuner's progress bar reports the moving-average loss as ``avr_loss=``."""

    def feed(self, line: str) -> list[tuple[str, int, float]]:
        return super().feed(line.replace("avr_loss=", "loss="))


def run_musubi(cmd: list[str], run_dir: Path, cfg: dict[str, Any], out: TextIO) -> int:
    """``run_trainer`` with musubi-tuner's loss name; samples move to ``output/samples`` after."""
    code = common.run_trainer(
        cmd, run_dir, cfg, out, script_name=SCRIPT_NAME, scraper=MusubiLogScraper()
    )
    drawn, samples = run_dir / "output" / "sample", run_dir / "output" / "samples"
    if drawn.is_dir() and not samples.exists():
        drawn.rename(samples)
    return code


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--config", required=True, help="path to run.json (its directory is the run)"
    )
    parser.add_argument(
        "--dry-run", action="store_true", help="write the dataset and prompt files, then exit"
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        run_dir, cfg = common.load_run(
            Path(args.config), script_name=SCRIPT_NAME, restore_missing_dataset=not args.dry_run
        )
        row = check_musubi_run(cfg)
        entries, skipped = build_dataset_entries(
            Path(cfg["dataset"]["path"]), cfg["dataset"]["caption_ext"]
        )
        if not entries:
            raise ConfigError(f"no captioned images in {cfg['dataset']['path']}")
        caches = cache_argv(run_dir, cfg, row)
        cmd = trainer_argv(run_dir, cfg, row)
    except (OSError, ValueError, KeyError) as exc:
        say(f"invalid run config {args.config}: {exc}")
        return 2
    if not args.dry_run:
        # Before any run file exists: a failed download must not leave a run that looks prepared.
        try:
            download_weights(cfg, row)
        except Exception as error:
            status = getattr(getattr(error, "response", None), "status_code", None)
            detail = f" (HTTP {status})" if status is not None else ""
            reason = " ".join(str(error).split())[:300]
            say(
                f"model preparation failed for {source_label(weight_roles(cfg), row)}: "
                f"{type(error).__name__}{detail}" + (f": {reason}" if reason else "")
            )
            return EXIT_MODEL_PREPARATION
    jsonl = run_dir / "dataset.jsonl"
    jsonl.write_text(
        "".join(json.dumps(e, ensure_ascii=False) + "\n" for e in entries), encoding="utf-8"
    )
    say(f"wrote {jsonl}: {len(entries)} images, {skipped} without a caption skipped")
    (run_dir / "dataset.toml").write_text(dataset_toml(run_dir, cfg), encoding="utf-8")
    say(f"wrote {run_dir / 'dataset.toml'}")
    if sampling(cfg):
        prompts = run_dir / "sample_prompts.txt"
        prompts.write_text("\n".join(sample_lines(cfg, row)) + "\n", encoding="utf-8")
        say(f"wrote {prompts}")
    for step in caches:
        say(f"cache command: {shlex.join(step)}")
    say(f"trainer command: {shlex.join(cmd)}")
    if cfg["hub"] is not None and cfg["hub"]["push_on_finish"]:
        say(f"push on finish: {shlex.join(common.push_lora_argv(run_dir, cfg))}")
    if args.dry_run:
        say("dry run: nothing started")
        return 0
    for step in caches:
        code = common.tee(step, cwd=run_dir, env=common.child_env(cfg), out=sys.stdout)
        if code != 0:
            say(f"caching exited with code {code}; trainer not started")
            return code
    with common.checkpoint_uploads(run_dir, cfg, "musubi", [run_dir / "output"], cfg["run_id"]):
        code = run_musubi(cmd, run_dir, cfg, sys.stdout)
    return common.finish(run_dir, cfg, code, sys.stdout, script_name=SCRIPT_NAME)


if __name__ == "__main__":
    sys.exit(main())
