#!/usr/bin/env python3
"""run.json -> ostris/ai-toolkit config.yaml -> run.py, with log tee and loss scraping (POD-SPEC §4.3).

    launch_aitoolkit.py --config /workspace/runs/<id>/run.json [--dry-run]

1. Validate run.json: an own copy of the RunConfig rules of POD-SPEC §4.1 (no podagent import).
   ``dataset.path`` must be an existing directory under ``<PODAGENT_WORKSPACE>/datasets``.
2. Write ``<run>/config.yaml``: ai-toolkit ``job: extension`` with one ``sd_trainer`` process:
   the model row's recipe, then run.json's ``TRAINER_SETTINGS`` (each one that is not null), then
   ``extra`` deep-merged last. ``--dry-run`` plans the regularisation set (below), prints its
   counts and stops with exit 0.
2b. Regularisation set, when run.json has ``regularization`` (regularization.py; POD-SPEC 4.3):
   a generated set was already drawn by the ``draw-regularization`` service and captioned by the
   app, so the launcher plans it again (same keys), checks the captions for triggers and copies
   the captioned images from ``<workspace>/regsets`` into ``<run>/regularization/``. The config
   then has a second ``is_reg`` dataset over that copy and ``train.reg_weight``. A provided folder
   is checked for triggers in its captions and copied. Bad input exits 2, a failed copy exits 1,
   both before the trainer starts.
   ``repa`` becomes ``process.repa`` (ai-toolkit's representation alignment; the patched trainer
   image reads it) and the log says where the encoder weights come from.
3. Spawn ``python /opt/ai-toolkit/run.py <run>/config.yaml`` and tee its output to stdout, which
   the agent points at ``<run>/trainer.log``. ``\\r``-separated progress-bar redraws are written
   as separate lines so the agent's line-based ``logs`` endpoint stays usable. While tee'ing,
   ``loss`` / ``lr`` / ``step`` patterns are scraped into ``<run>/tensorboard/`` as
   ``scraped/loss`` and ``scraped/lr`` through ``torch.utils.tensorboard.SummaryWriter`` when
   it is importable; otherwise scraping is skipped with one line in the log.
4. On exit 0 with ``hub.push_on_finish``, run the sibling ``push_lora.py`` (agent venv).
5. Exit with the trainer's code; when the trainer succeeded but the push did not, with the
   push's code, so a nonzero exit always means something did not land.

The run directory is the directory holding run.json. ``extra`` keys ``job``/``config``/``meta``
merge at the document root; every other key merges into ``config.process[0]`` (so
``{"train": {"optimizer": "prodigy"}}`` does what one expects). Mappings merge recursively;
lists and scalars are replaced. ``extra`` cannot take the trainer out of the workspace: after
the merge, ``training_folder``, ``log_dir`` and ``datasets[*].folder_path`` must resolve under
``PODAGENT_WORKSPACE`` (or the run directory), ``model.name_or_path`` must be a Hub id or such
a path, and ``config.name`` must be a plain run id (``check_native_paths``); otherwise exit 2.

Every ai-toolkit key that has not been confirmed against the pinned checkout carries a
``# VERIFY`` comment (POD-SPEC §4.2). Resume: ai-toolkit continues from the newest checkpoint it
finds in ``training_folder/<name>`` on its own (VERIFY), so an existing ``output/`` is left alone.

Environment: ``PODAGENT_WORKSPACE`` (default ``/workspace``), ``AI_TOOLKIT_DIR`` (default
``/opt/ai-toolkit``), ``POD_AGENT_PYTHON`` (interpreter for push_lora.py; default
``/opt/venvs/agent/bin/python``, else this interpreter), ``HF_TOKEN`` (or ``hf_token`` in
run.json, which is passed to children through the environment only).

Standard library only at import time; PyYAML writes config.yaml when importable, else the small
emitter in sibling ``launch_common.py`` does. Shared RunConfig validation, YAML writing, log tee,
scraping and Hub finish live in ``launch_common.py``, loaded by path with
``importlib.util.spec_from_file_location`` so ``python -I`` stays self-contained.
"""

from __future__ import annotations

import argparse
import copy
import importlib.util
import json
import os
import runpy
import shlex
import sys
from collections.abc import Callable
from pathlib import Path
from types import ModuleType
from typing import Any, NamedTuple

SCRIPT_NAME = "launch_aitoolkit"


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
    """Validate a decoded run.json for AI Toolkit (which allows training-time augmentation)."""
    return common.validate_run_config(
        raw, workspace, allow_missing_dataset=allow_missing_dataset, allow_augmentation=True
    )


AI_TOOLKIT_DIR_ENV = "AI_TOOLKIT_DIR"
DEFAULT_AI_TOOLKIT_DIR = "/opt/ai-toolkit"
ROOT_KEYS = frozenset({"job", "config", "meta"})

# Regularisation sets and REPA (run.json top-level keys; docs/model-table.md; POD-SPEC 4.1, 4.3).
REGULARIZATION_SCRIPT = "regularization.py"
REGULARIZATION_DIR = "regularization"  # <run>/regularization/: the copy the trainer reads
UNSUPPORTED_REGULARIZATION = (
    "Generated regularisation images need a supported model. Provide your own images instead."
)
RECIPE_SETS_THESE = "this model's own recipe sets these; change them through extra"
UNSUPPORTED_REPA = "Representation alignment is not available for this model."
GENERATION_KEYS = frozenset({"steps", "guidance_scale", "seed"})
REPA_DEFAULT_ENCODER = "facebook/dinov2-giant"  # ai-toolkit's own default

YAML_HEADER = (
    "# ai-toolkit config written by launch_aitoolkit.py from run.json (POD-SPEC §4.3).\n"
    '# Regenerated at every start; put overrides in run.json "extra", not here.\n'
    "# Keys marked VERIFY in launch_aitoolkit.py are not yet confirmed against the pinned checkout.\n"
)


def model_table() -> dict[str, Any]:
    """``model_table.py``'s namespace: the scripts run under ``python -I``, so no sibling import."""
    return runpy.run_path(str(Path(__file__).with_name("model_table.py")))


def model_block(base_model: str) -> dict[str, Any]:
    """ai-toolkit ``model`` section for a base model id or path (POD-SPEC §4.3).

    The model table's exact row for this trainer, else its family match (custom paths such as
    ``/workspace/models/MiniMax-H3``), else ``name_or_path`` only; any other family sets
    ``extra.model.arch`` in run.json.
    """
    return model_table()["aitoolkit_model_block"](base_model)


def apply_row_recipe(process: dict[str, Any], row: dict[str, Any]) -> None:
    """A generic row's trainer settings over the skeleton, in place and before ``extra`` merges.

    The skeleton already carries FLUX's values, so for FLUX this changes nothing; a row whose
    recipe differs (precision, checkpointing, optimizer, learning-rate schedule, checkpoint
    retention, caption dropout) gets its own. A row can also list further ``process`` keys under
    ``trainer_options.process`` (Qwen-Image-2.1's ``train.timestep_type`` and
    ``train.cache_text_embeddings``): they merge over the skeleton here and under run.json's
    trainer settings and ``extra``, which still win.
    """
    architecture, recipe = row["architecture"], row["recipe"]
    process["train"]["dtype"] = architecture["dtype"]
    process["train"]["gradient_checkpointing"] = architecture["gradient_checkpointing"]
    process["train"]["optimizer"] = recipe["optimizer"]
    if recipe["lr_scheduler"] is not None:
        set_lr_schedule(process["train"], recipe["lr_scheduler"], recipe["lr_warmup_steps"])
    if recipe["checkpoints"]["dtype"] is not None:
        process["save"]["dtype"] = recipe["checkpoints"]["dtype"]
    process["save"]["max_step_saves_to_keep"] = recipe["checkpoints"]["keep"]
    if recipe["caption_dropout"] is not None:
        for dataset in process["datasets"]:
            dataset["caption_dropout_rate"] = recipe["caption_dropout"]
    trainer_options = row.get("trainer_options") or {}
    dataset_defaults = trainer_options.get("dataset")
    if dataset_defaults:
        process["datasets"] = [
            common.deep_merge(dataset, dataset_defaults) for dataset in process["datasets"]
        ]
    options = trainer_options.get("process")
    if options:
        process.update(common.deep_merge(process, options))
    sample_model = trainer_options.get("sample_model")
    if sample_model is not None:
        process["model"].setdefault("model_kwargs", {})["sample_model"] = sample_model
    generation = row["preview"].get("generation")
    if generation is not None:
        process["sample"].update(
            sample_steps=generation["steps"], guidance_scale=generation["guidance_scale"]
        )


def apply_run_settings(process: dict[str, Any], cfg: dict[str, Any]) -> None:
    """run.json's ``TRAINER_SETTINGS`` over the row's recipe, in place and before ``extra`` merges.

    A null setting leaves the recipe's value. The regularisation dataset is copied from the first
    dataset after this, so it trains with the same caption dropout.
    """
    if cfg.get("caption_dropout") is not None:
        for dataset in process["datasets"]:
            dataset["caption_dropout_rate"] = cfg["caption_dropout"]
    train = process["train"]
    if cfg.get("gradient_checkpointing") is not None:
        train["gradient_checkpointing"] = cfg["gradient_checkpointing"]
    if cfg.get("optimizer") is not None:
        train["optimizer"] = cfg["optimizer"]
    scheduler, warmup = cfg.get("lr_scheduler"), cfg.get("lr_warmup_steps")
    if scheduler is None and warmup is None:
        return
    scheduler = scheduler or train.get("lr_scheduler", "constant")  # ai-toolkit's default
    if warmup is not None and scheduler != common.WARMUP_SCHEDULER:
        raise ConfigError(f"lr_warmup_steps: needs lr_scheduler {common.WARMUP_SCHEDULER}")
    if warmup is None:
        warmup = (train.get("lr_scheduler_params") or {}).get("num_warmup_steps", 0)
    set_lr_schedule(train, scheduler, warmup)


def set_lr_schedule(train: dict[str, Any], scheduler: str, warmup: int | None) -> None:
    """``train.lr_scheduler`` and its warmup, in place.

    ai-toolkit passes ``lr_scheduler_params`` to the schedule's constructor, and only the warmup
    schedule takes ``num_warmup_steps``, so another schedule must not inherit one.
    """
    params = {
        key: value
        for key, value in (train.get("lr_scheduler_params") or {}).items()
        if key != "num_warmup_steps"
    }
    if scheduler == common.WARMUP_SCHEDULER:
        params["num_warmup_steps"] = warmup or 0
    train["lr_scheduler"] = scheduler
    if params:
        train["lr_scheduler_params"] = params
    else:
        train.pop("lr_scheduler_params", None)


def check_trainer_settings(cfg: dict[str, Any], hook: str | None) -> None:
    """A ``trainer_config`` hook builds the whole recipe itself (H3), so run.json cannot set these."""
    settings = [key for key in common.TRAINER_SETTINGS if cfg.get(key) is not None]
    if hook is not None and settings:
        raise ConfigError(", ".join(settings) + ": " + RECIPE_SETS_THESE)


def _regularization_errors(
    block: dict[str, Any], cfg: dict[str, Any], row: dict[str, Any] | None, workspace: Path
) -> list[str]:
    """What this model and the launcher's own mapping need of ``regularization`` (POD-SPEC 4.1).

    Values (counts, weights, generation settings) are the user's own and are not judged here.
    """
    source = block.get("source")
    needed = {
        "generate": ("images", "weight", "class_nouns", "generation", "captions"),
        "folder": ("path", "weight"),
    }
    if source not in needed:
        return ["regularization.source: must be 'generate' or 'folder'"]
    errors = [f"regularization.{key}: required" for key in needed[source] if key not in block]
    if not model_table()["supports_regularization"](row, source):
        errors.append(UNSUPPORTED_REGULARIZATION)
    if errors:
        return errors
    if source == "folder":
        path, root = block["path"], workspace / "datasets"
        if not common.is_under(path, (root,)) or Path(path).resolve() == root.resolve():
            errors.append(f"regularization.path: must be an absolute path under {root}")
        return errors
    nouns = block["class_nouns"]
    if not isinstance(nouns, dict) or not all(
        isinstance(k, str) and isinstance(v, str) and v.strip() for k, v in nouns.items()
    ):
        errors.append("regularization.class_nouns: must map each trigger to a non-blank noun")
    elif set(nouns) != set(cfg["triggers"]):
        problems = [f"missing {t}" for t in cfg["triggers"] if t not in nouns]
        problems += [f"unknown {t}" for t in nouns if t not in cfg["triggers"]]
        errors.append(
            "regularization.class_nouns: must name every trigger and no other ("
            + ", ".join(problems)
            + ")"
        )
    generation = block["generation"]
    if not isinstance(generation, dict) or GENERATION_KEYS - generation.keys():
        errors.append(
            "regularization.generation: must be an object with steps, guidance_scale and seed"
        )
    return errors


def _repa_errors(block: dict[str, Any], row: dict[str, Any] | None, workspace: Path) -> list[str]:
    """What this model needs of ``repa``: a row that offers it, and an encoder that can be loaded.

    The block's values reach the trainer as they are.
    """
    if row is None or not row.get("repa"):
        return [UNSUPPORTED_REPA]
    encoder = block.get("encoder")
    if encoder is not None and not common.is_model_ref(encoder, (workspace,)):
        return ["repa.encoder: must be a Hub id ('owner/name') or a path under the workspace"]
    return []


def check_regularization_and_repa(cfg: dict[str, Any]) -> None:
    """Refuse a ``regularization`` / ``repa`` block this model or these values cannot take."""
    regularization, repa = cfg.get("regularization"), cfg.get("repa")
    if regularization is None and repa is None:
        return
    workspace = common.workspace_root()
    row = model_table()["exact_row"](cfg["base_model"], "aitoolkit")
    errors: list[str] = []
    if regularization is not None:
        errors += _regularization_errors(regularization, cfg, row, workspace)
    if repa is not None:
        errors += _repa_errors(repa, row, workspace)
    if errors:
        raise ConfigError("; ".join(errors))


def build_native_config(cfg: dict[str, Any], run_dir: Path) -> dict[str, Any]:
    """The ai-toolkit document for a validated run config: the mapping table of POD-SPEC §4.3."""
    check_regularization_and_repa(cfg)
    size = max(cfg["resolution"])
    sampling = cfg["sample_every"] > 0 and bool(cfg["sample_prompts"])
    process: dict[str, Any] = {
        "type": "sd_trainer",
        "training_folder": str(run_dir / "output"),  # ai-toolkit writes output/<run_id>/ inside
        "device": "cuda:0",  # the agent sets CUDA_VISIBLE_DEVICES; the trainer sees cuda:0..k-1
        # Captions already contain their mapped concepts; no global trigger is injected.
        "log_dir": str(run_dir / "tensorboard"),  # VERIFY: native TensorBoard logging; ai-toolkit
        # creates <log_dir>/<name>_<timestamp>/ next to the scraper's own file. The agent's
        # events reader scans <run>/tensorboard recursively, so both reach /runs/{id}/events.
        "network": {"type": "lora", "linear": cfg["rank"], "linear_alpha": cfg["alpha"]},
        "save": {
            "dtype": "float16",
            "save_every": cfg["save_every"],
            "max_step_saves_to_keep": 4,
            "push_to_hub": False,  # pushing is push_lora.py's job
        },
        "datasets": [
            {
                "folder_path": cfg["dataset"]["path"],
                "caption_ext": cfg["dataset"]["caption_ext"],
                "resolution": list(cfg["resolution"]),
                "cache_latents_to_disk": True,
                "caption_dropout_rate": 0.05,
            }
        ],
        "train": {
            "batch_size": cfg["batch_size"],
            "steps": cfg["steps"],
            "gradient_accumulation_steps": cfg["gradient_accumulation"],
            "lr": cfg["learning_rate"],
            "dtype": "bf16",
            "optimizer": "adamw8bit",
            "noise_scheduler": "flowmatch",
            "gradient_checkpointing": True,
            "train_text_encoder": False,
            "disable_sampling": not sampling,
        },
        "model": model_block(cfg["base_model"]),
        "sample": {
            "sampler": "flowmatch",
            # ai-toolkit takes step % sample_every, so 0 must not reach it; disable_sampling does
            "sample_every": cfg["sample_every"] if sampling else cfg["steps"],
            "width": size,
            "height": size,
            "prompts": list(cfg["sample_prompts"]),
            "seed": cfg["seed"],
            "guidance_scale": 4,
            "sample_steps": 20,
        },
    }
    # The table's exact row for this base model: the generic recipe keys, or a trainer_config hook.
    table = model_table()
    row = table["exact_row"](cfg["base_model"], "aitoolkit")
    hook = table["hook"](row, "trainer_config") if row is not None else None
    check_trainer_settings(cfg, hook)
    if row is not None and hook is None:
        apply_row_recipe(process, row)
    apply_run_settings(process, cfg)
    # Regularisation weight and REPA are run.json's explicit values; `extra` still wins over both.
    regularization = cfg.get("regularization")
    if regularization is not None:
        process["train"]["reg_weight"] = regularization["weight"]
    if cfg.get("repa") is not None:
        process["repa"] = dict(cfg["repa"])  # the keys are ai-toolkit's own, one to one
    # VERIFY: resume. ai-toolkit continues from the newest checkpoint in training_folder/<name>
    # by itself; nothing is deleted here, so a restart with an existing output/ resumes.
    extra = cfg["extra"]
    process = common.deep_merge(process, {k: v for k, v in extra.items() if k not in ROOT_KEYS})
    document: dict[str, Any] = {
        "job": "extension",
        "config": {"name": cfg["run_id"], "process": [process]},
        "meta": {"name": "[name]", "version": "1.0"},
    }
    document = common.deep_merge(document, {k: v for k, v in extra.items() if k in ROOT_KEYS})
    if hook is not None:
        TRAINER_CONFIG_HOOKS[hook].build(cfg, run_dir, document, extra)
    check_native_paths(document, run_dir)
    transforms = runpy.run_path(str(Path(__file__).with_name("training_transforms.py")))
    try:
        transforms["native_transforms"](cfg, run_dir, document["config"]["process"][0])
    except ValueError as error:
        raise ConfigError(str(error)) from error
    if regularization is not None:
        add_regularization_dataset(document["config"]["process"][0], run_dir)
    check_native_paths(document, run_dir)
    return document


def add_regularization_dataset(process: dict[str, Any], run_dir: Path) -> None:
    """Append the regularisation set as a second dataset: a copy of the merged first one.

    Copying keeps resolution, caption extension and dropout, and the caching settings (ai-toolkit
    requires ``cache_text_embeddings`` equal on all datasets). Done after ``extra`` merged, so the
    copy follows the final custom or generic recipe; ``extra`` defining its own ``is_reg`` dataset
    would leave two sources of truth, so that is refused.
    """
    datasets = process.get("datasets")
    if not isinstance(datasets, list) or not datasets or not isinstance(datasets[0], dict):
        raise ConfigError("regularization needs a first dataset to copy; extra emptied datasets")
    if any(isinstance(d, dict) and d.get("is_reg") for d in datasets):
        raise ConfigError("extra already defines a regularisation dataset")
    process["datasets"] = [
        *datasets,
        {
            **copy.deepcopy(datasets[0]),
            "folder_path": str(run_dir / REGULARIZATION_DIR),
            "is_reg": True,
            # Regularisation is a still-image set, including when the subject dataset is video.
            "num_frames": 1,
            "do_audio": False,
            "mask_path": None,
            "alpha_mask": False,
            "invert_mask": False,
            "flip_x": False,
            "flip_y": False,
            "augments": [],
            "augmentations": [],
        },
    ]


def minimax_h3_trainer_config(
    cfg: dict[str, Any], run_dir: Path, document: dict[str, Any], extra: dict[str, Any]
) -> None:
    """The ``minimax_h3`` trainer_config hook: H3's quality recipe over the generic document."""
    rules = runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))
    groups = runpy.run_path(str(Path(__file__).with_name("h3_dataset.py")))["dataset_groups"](
        cfg, run_dir
    )
    quality = rules["quality_settings"](video=any(d["num_frames"] > 1 for d in groups))
    if cfg.get("initialization"):
        quality = common.deep_merge(
            quality, rules["read_initialization"](run_dir, cfg["initialization"], cfg["rank"])
        )
    quality = common.deep_merge(quality, extra)
    paired = any("control_path_1" in row for row in groups)
    reference = rules["REFERENCE_PARTITION"]
    if paired:
        quality = rules["reference_settings"](quality)
    elif quality["model"].get("model_kwargs", {}).get("partition") == reference:
        raise ConfigError("The H3 Ref2VA model trains only on a paired dataset with pairs.json")
    rules["validate_guidance"](quality)
    process = document["config"]["process"][0]
    process.pop("dataset", None)
    process.pop("trigger_word", None)
    process["training_folder"] = str(run_dir / "output")
    process["log_dir"] = str(run_dir / "tensorboard")
    process["device"] = "cuda:0"
    document["job"] = "extension"
    document["config"]["name"] = cfg["run_id"]
    document["config"]["process"] = [process]
    adapter = rules["effective_adapter"](quality)
    model = quality["model"].copy()
    model.pop("use_training_adapter", None)
    model.pop("training_adapter", None)
    process["model"] = common.deep_merge(
        rules["model_config"](
            common.workspace_root(),
            training_adapter=adapter,
            partition=reference if paired else "fl2va_pruned",
        ),
        model,
    )
    process["network"] = common.deep_merge(process["network"], quality["network"])
    process["network"].update(linear=cfg["rank"], linear_alpha=cfg["alpha"])
    process["save"] = common.deep_merge(process["save"], quality["save"])
    process["save"]["save_every"] = cfg["save_every"]
    process["train"] = common.deep_merge(process["train"], quality["train"])
    process["train"].update(
        steps=cfg["steps"],
        lr=cfg["learning_rate"],
        batch_size=cfg["batch_size"],
        gradient_accumulation=cfg["gradient_accumulation"],
    )
    process["train"].pop("gradient_accumulation_steps", None)
    process["datasets"] = [common.deep_merge(quality["dataset"], row) for row in groups]
    if cfg.get("initialization"):
        process["network"]["pretrained_lora_path"] = str(run_dir / "initial-lora.safetensors")
        rules["validate_weights"](
            run_dir / "initial-lora.safetensors",
            cfg["rank"],
            process["network"].get("network_kwargs"),
        )
        if not cfg["resume"]:
            if any((run_dir / "output").rglob("*.safetensors")):
                raise ConfigError("External initial weights require a new run without old outputs")
            process["train"]["start_step"] = 0
        else:
            # A real same-run Resume restores the newest checkpoint's saved step.
            process["train"].pop("start_step", None)
    process["sample"].update(num_frames=1, fps=24)
    # A sampled run also draws the untrained model at step 0: the row every later one is read
    # against. The recipe's own choice wins when it names one.
    if not process["train"]["disable_sampling"]:
        # AI Toolkit defaults an omitted neg to False. H3 calls strip() on both cached prompts.
        sample = process["sample"]
        sample.setdefault("neg", "")
        for row in (sample, *sample.get("samples", [])):
            if not isinstance(row.get("neg", sample["neg"]), str):
                raise ConfigError("H3 sample.neg must be text")
        if "skip_first_sample" not in extra.get("train", {}):
            process["train"]["skip_first_sample"] = False


def minimax_h3_prelaunch(native: dict[str, Any]) -> None:
    """The ``minimax_h3`` hook's pre-launch step: fetch the pinned assets the config points at."""
    rules = runpy.run_path(str(Path(__file__).with_name("h3_recipe.py")))
    model = native["config"]["process"][0]["model"]
    rules["download_assets"](
        common.workspace_root(),
        training_adapter=rules["adapter_named"](model.get("assistant_lora_path")),
        partition=model["model_kwargs"]["partition"],
    )


class TrainerConfigHook(NamedTuple):
    build: Callable[[dict[str, Any], Path, dict[str, Any], dict[str, Any]], None]
    prelaunch: Callable[[dict[str, Any]], None]


# Registered names; ``model_table.HOOKS["trainer_config"]`` lists the same ones.
TRAINER_CONFIG_HOOKS: dict[str, TrainerConfigHook] = {
    "minimax_h3": TrainerConfigHook(minimax_h3_trainer_config, minimax_h3_prelaunch),
}


def check_native_paths(document: dict[str, Any], run_dir: Path) -> None:
    """Every path the merged document hands ai-toolkit must stay inside the workspace.

    ``extra`` merges last and may name anything, so the check runs on the final document
    rather than on ``extra``: ``training_folder`` and ``log_dir`` (written to), every
    ``datasets[*].folder_path`` (read), ``model.name_or_path`` (a Hub id or a local path) and
    ``config.name`` (a folder created under ``training_folder``, so it must be a plain run id),
    and ``repa.encoder`` (a Hub id or a local path, like the model).
    Allowed roots: ``PODAGENT_WORKSPACE`` and the run directory. Raises ConfigError listing
    every violation.
    """
    roots = (common.workspace_root(), run_dir)
    errors: list[str] = []
    config = document.get("config")
    if not isinstance(config, dict):
        raise ConfigError("config: must be a mapping")
    name = config.get("name")
    if not isinstance(name, str) or not common.RUN_ID_RE.match(name):
        errors.append(
            "config.name: must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ "
            f"(it names a folder under training_folder), got {name!r}"
        )
    processes = config.get("process")
    if not isinstance(processes, list) or not processes:
        raise ConfigError("config.process: must be a non-empty list")
    for index, process in enumerate(processes):
        label = f"config.process[{index}]"
        if not isinstance(process, dict):
            errors.append(f"{label}: must be a mapping")
            continue
        common.require_path(
            errors, f"{label}.training_folder", process.get("training_folder"), roots
        )
        if process.get("log_dir") is not None:  # null: no native logging, nothing to check
            common.require_path(errors, f"{label}.log_dir", process.get("log_dir"), roots)
        model = process.get("model")
        if not isinstance(model, dict):
            errors.append(f"{label}.model: must be a mapping")
        else:
            common.require_model_ref(
                errors, f"{label}.model.name_or_path", model.get("name_or_path"), roots
            )
        repa = process.get("repa")
        if isinstance(repa, dict) and repa.get("encoder") is not None:
            common.require_model_ref(errors, f"{label}.repa.encoder", repa["encoder"], roots)
        datasets = process.get("datasets")
        if not isinstance(datasets, list):
            errors.append(f"{label}.datasets: must be a list")
            continue
        for j, dataset in enumerate(datasets):
            if not isinstance(dataset, dict):
                errors.append(f"{label}.datasets[{j}]: must be a mapping")
                continue
            common.require_path(
                errors, f"{label}.datasets[{j}].folder_path", dataset.get("folder_path"), roots
            )
    if errors:
        raise ConfigError("; ".join(errors))


def regularization_namespace() -> dict[str, Any]:
    """``regularization.py``'s functions, loaded the way the other scripts are (``python -I``)."""
    return runpy.run_path(str(Path(__file__).with_name(REGULARIZATION_SCRIPT)))


def prepare_regularization(cfg: dict[str, Any], run_dir: Path, *, dry_run: bool = False) -> int:
    """Have the regularisation set ready in ``<run>/regularization/``; 0, 2 (bad input) or 1.

    A copy this run already made for the same ``regularization`` block is used as it is (Resume).
    Otherwise a generated set is planned again and its captioned images are copied from the shared
    cache, and a provided folder is checked and copied. A dry run plans and checks but copies
    nothing.
    """
    block = cfg.get("regularization")
    if block is None:
        return 0
    reg = regularization_namespace()
    try:
        current = None if dry_run else reg["existing_copy"](run_dir, block)
        if current is not None:
            say(f"regularisation: using the {len(current['images'])} images this run copied")
        elif block["source"] == "folder":
            manifest = reg["check_folder"](cfg, run_dir, common.workspace_root(), copy=not dry_run)
            say(f"regularisation: {len(manifest['images'])} images from {block['path']}")
        else:
            plan = reg["plan_generated"](cfg, run_dir, common.workspace_root())
            say(reg["plan_summary"](plan))
            if not dry_run:
                count = len(reg["materialize"](cfg, run_dir, plan)["images"])
                say(f"regularisation: {count} images ready in {run_dir / REGULARIZATION_DIR}")
        return 0
    except reg["InputError"] as error:
        say(str(error))
        return 2
    except (reg["GenerationError"], OSError) as error:
        say(f"regularisation failed: {error}")
        return 1


def repa_encoder_line(native: dict[str, Any]) -> str | None:
    """Where REPA's encoder weights come from, for the log; None when REPA is off.

    The patched trainer downloads them through ``from_pretrained`` into ``HF_HOME`` (the model
    cache on the volume) on the first caching pass, which is a long pause that this line explains.
    """
    repa = native["config"]["process"][0].get("repa")
    if not isinstance(repa, dict) or repa.get("enabled") is False:
        return None
    encoder = repa.get("encoder") or REPA_DEFAULT_ENCODER
    if encoder.startswith("/"):
        return f"REPA encoder {encoder}: read from this storage"
    home = Path(os.environ.get("HF_HOME") or Path.home() / ".cache" / "huggingface")
    snapshots = home / "hub" / ("models--" + encoder.replace("/", "--")) / "snapshots"
    if snapshots.is_dir() and any(snapshots.iterdir()):
        return f"REPA encoder {encoder}: already in the model cache"
    return f"REPA encoder {encoder}: downloaded on first use into the model cache"


def trainer_argv(run_dir: Path, cfg: dict[str, Any]) -> list[str]:
    """``python /opt/ai-toolkit/run.py <run>/config.yaml`` in this (the aitoolkit) venv."""
    del cfg  # the command does not depend on the config; tests replace this function
    root = Path(os.environ.get(AI_TOOLKIT_DIR_ENV) or DEFAULT_AI_TOOLKIT_DIR)
    return [sys.executable, str(root / "run.py"), str(run_dir / "config.yaml")]  # VERIFY: CLI


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--config", required=True, help="path to run.json (its directory is the run)"
    )
    parser.add_argument("--dry-run", action="store_true", help="write config.yaml and exit")
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        run_dir, cfg = common.load_run(
            Path(args.config),
            script_name=SCRIPT_NAME,
            restore_missing_dataset=not args.dry_run,
            allow_augmentation=True,
        )
        native = build_native_config(cfg, run_dir)
    except (OSError, ValueError) as exc:
        say(f"invalid run config {args.config}: {exc}")
        return 2
    config_yaml = run_dir / "config.yaml"
    common.write_yaml(config_yaml, native, YAML_HEADER)
    native_snapshot = run_dir / "native-config.json.tmp"
    native_snapshot.write_text(json.dumps(native, indent=2) + "\n")
    os.replace(native_snapshot, run_dir / "native-config.json")
    say(f"wrote {config_yaml}")
    cmd = trainer_argv(run_dir, cfg)
    say(f"trainer command: {shlex.join(cmd)}")
    if cfg["hub"] is not None and cfg["hub"]["push_on_finish"]:
        say(f"push on finish: {shlex.join(common.push_lora_argv(run_dir, cfg))}")
    announce = repa_encoder_line(native)
    if announce is not None:
        say(announce)
    code = prepare_regularization(cfg, run_dir, dry_run=args.dry_run)
    if code != 0:
        return code
    if args.dry_run:
        say("dry run: trainer not started")
        return 0
    table = model_table()
    row = table["exact_row"](cfg["base_model"], "aitoolkit")
    hook = table["hook"](row, "trainer_config") if row is not None else None
    if hook is not None:
        TRAINER_CONFIG_HOOKS[hook].prelaunch(native)
    name = native["config"]["name"]
    checkpoints = [
        Path(process["training_folder"])
        / (name if process.get("name") is None else process["name"])
        for process in native["config"]["process"]
        if isinstance(process.get("network"), dict)
        and not (process.get("train") or {}).get("merge_network_on_save")
    ]
    with common.checkpoint_uploads(run_dir, cfg, "aitoolkit", checkpoints, name):
        code = common.run_trainer(cmd, run_dir, cfg, sys.stdout, script_name=SCRIPT_NAME)
    return common.finish(run_dir, cfg, code, sys.stdout, script_name=SCRIPT_NAME)


if __name__ == "__main__":
    sys.exit(main())
