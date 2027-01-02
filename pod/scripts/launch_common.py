"""Shared RunConfig validation, YAML writing, log tee/scraping and Hub finish for launch_*.py.

Loaded by sibling path through ``importlib.util.spec_from_file_location`` so each launcher keeps
working under ``python -I`` without duplicating this code or injecting symbols into globals.
This module carries no per-launcher mutable state: callers pass ``script_name`` explicitly.
"""

from __future__ import annotations

import codecs
import contextlib
import json
import math
import os
import re
import runpy
import shlex
import signal
import subprocess
import sys
import threading
from pathlib import Path
from typing import Any, TextIO

RUN_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
REPO_ID_RE = re.compile(r"^[\w.-]+/[\w.-]+$")
MODEL_ID_RE = re.compile(r"^[\w.-]+(?:/[\w.-]+)?$")  # Hub id: "owner/name" or a bare "name"
CAPTION_EXT_RE = re.compile(r"^\.?[A-Za-z0-9]{1,16}$")
DEFAULT_WORKSPACE = "/workspace"
DEFAULT_AGENT_PYTHON = "/opt/venvs/agent/bin/python"
DEFAULT_RESOLUTION = [512, 768, 1024]
CHILD_GRACE_SECONDS = 5.0  # SIGTERM -> this long -> SIGKILL, when the tee itself fails

# Trainer settings that override the model's own recipe (POD-SPEC 4.1). Absent or null means the
# recipe's value. AI Toolkit only: the LTX and musubi wrappers refuse them, as they refuse
# regularization.
TRAINER_SETTINGS = (
    "caption_dropout",
    "gradient_checkpointing",
    "optimizer",
    "lr_scheduler",
    "lr_warmup_steps",
)
OPTIMIZER_RE = re.compile(r"^[A-Za-z0-9_]{1,32}$")  # an ai-toolkit optimizer name
# The learning-rate schedules ai-toolkit builds from a name and the run's steps alone; only the
# warmup schedule takes a parameter, lr_warmup_steps.
LR_SCHEDULERS = ("constant", "constant_with_warmup", "cosine")
WARMUP_SCHEDULER = "constant_with_warmup"

_TOP_KEYS = frozenset(
    {
        *TRAINER_SETTINGS,
        "run_id",
        "dataset",
        "triggers",
        "profile",
        "base_model",
        "train_audio",
        "steps",
        "learning_rate",
        "rank",
        "alpha",
        "resolution",
        "batch_size",
        "gradient_accumulation",
        "seed",
        "save_every",
        "sample_every",
        "sample_prompts",
        "hub",
        "hf_token",
        "extra",
        "resume",
        "initialization",
        "regularization",
        "repa",
        "augmentation",
    }
)
_REQUIRED_KEYS = ("run_id", "dataset", "triggers", "base_model")
_DATASET_KEYS = frozenset({"path", "caption_ext"})
_HUB_KEYS = frozenset({"repo_id", "private", "push_on_finish"})


def say(script_name: str, message: str) -> None:
    """One line from the wrapper itself, on stdout like the trainer's output."""
    print(f"[{script_name}] {message}", flush=True)


class ConfigError(ValueError):
    """run.json violates the RunConfig rules; the message lists every problem found."""


def _is_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _is_number(value: Any) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool) and math.isfinite(value)


def _validate_dataset(
    value: Any, workspace: Path | None, errors: list[str], *, allow_missing: bool = False
) -> dict[str, str]:
    out = {"path": "", "caption_ext": "txt"}
    if not isinstance(value, dict):
        errors.append("dataset: must be an object with path and caption_ext")
        return out
    unknown = sorted(set(value) - _DATASET_KEYS)
    if unknown:
        errors.append("dataset: unknown keys: " + ", ".join(unknown))
    path = value.get("path")
    if not isinstance(path, str) or not path.strip():
        errors.append("dataset.path: must be a non-empty string")
    else:
        resolved = Path(path).expanduser().resolve()
        if workspace is not None:
            root = (workspace / "datasets").resolve()
            if not resolved.is_relative_to(root):
                errors.append(f"dataset.path: must resolve under {root}")
            elif not resolved.is_dir() and not (allow_missing and not resolved.exists()):
                errors.append(f"dataset.path: {resolved} is not a directory")
        out["path"] = str(resolved)
    ext = value.get("caption_ext", "txt")
    if not isinstance(ext, str) or not CAPTION_EXT_RE.match(ext):
        errors.append("dataset.caption_ext: must be a short alphanumeric extension")
    else:
        out["caption_ext"] = ext.lstrip(".")
    return out


def _validate_hub(value: Any, errors: list[str]) -> dict[str, Any] | None:
    if value is None:
        return None
    if not isinstance(value, dict):
        errors.append("hub: must be an object or null")
        return None
    unknown = sorted(set(value) - _HUB_KEYS)
    if unknown:
        errors.append("hub: unknown keys: " + ", ".join(unknown))
    repo_id = value.get("repo_id")
    if not isinstance(repo_id, str) or not REPO_ID_RE.match(repo_id):
        errors.append("hub.repo_id: must look like owner/name")
    out: dict[str, Any] = {"repo_id": repo_id, "private": True, "push_on_finish": False}
    for key in ("private", "push_on_finish"):
        flag = value.get(key, out[key])
        if isinstance(flag, bool):
            out[key] = flag
        else:
            errors.append(f"hub.{key}: must be true or false")
    return out


def _validate_trainer_settings(raw: dict[str, Any], errors: list[str]) -> dict[str, Any]:
    """``TRAINER_SETTINGS`` with null for each one run.json leaves to the model's recipe."""
    out: dict[str, Any] = dict.fromkeys(TRAINER_SETTINGS)
    dropout = raw.get("caption_dropout")
    if dropout is not None:
        if _is_number(dropout) and 0 <= dropout <= 1:
            out["caption_dropout"] = float(dropout)
        else:
            errors.append("caption_dropout: must be a number from 0 to 1, or null")
    checkpointing = raw.get("gradient_checkpointing")
    if checkpointing is not None:
        if isinstance(checkpointing, bool):
            out["gradient_checkpointing"] = checkpointing
        else:
            errors.append("gradient_checkpointing: must be true, false or null")
    optimizer = raw.get("optimizer")
    if optimizer is not None:
        if isinstance(optimizer, str) and OPTIMIZER_RE.match(optimizer):
            out["optimizer"] = optimizer
        else:
            errors.append("optimizer: must be an optimizer name such as adamw8bit, or null")
    scheduler = raw.get("lr_scheduler")
    if scheduler is not None:
        if scheduler in LR_SCHEDULERS:
            out["lr_scheduler"] = scheduler
        else:
            errors.append("lr_scheduler: must be one of " + ", ".join(LR_SCHEDULERS) + ", or null")
    warmup = raw.get("lr_warmup_steps")
    if warmup is not None:
        if _is_int(warmup) and warmup >= 0:
            out["lr_warmup_steps"] = warmup
        else:
            errors.append("lr_warmup_steps: must be an integer >= 0, or null")
    return out


def validate_run_config(
    raw: Any,
    workspace: Path | None = None,
    *,
    allow_missing_dataset: bool = False,
    allow_augmentation: bool = False,
) -> dict[str, Any]:
    """Validate a decoded run.json (POD-SPEC §4.1) and return it with defaults applied.

    ``alpha`` defaults to ``rank``; ``resolution`` is always a list; ``dataset.path`` is resolved
    and, when ``workspace`` is given, must be an existing directory under ``<workspace>/datasets``.
    Unknown keys are rejected, as the agent's pydantic model does. Raises ConfigError listing every
    violation at once.
    """
    if not isinstance(raw, dict):
        raise ConfigError("run config must be a JSON object")
    errors: list[str] = []
    unknown = sorted(set(raw) - _TOP_KEYS)
    if unknown:
        errors.append("unknown keys: " + ", ".join(unknown))
    for key in _REQUIRED_KEYS:
        if key not in raw:
            errors.append(f"{key}: required")

    def get_int(key: str, default: int, minimum: int) -> int:
        value = raw.get(key, default)
        if not _is_int(value) or value < minimum:
            errors.append(f"{key}: must be an integer >= {minimum}")
            return default
        return value

    def get_str_list(key: str, required: bool) -> list[str]:
        value = raw.get(key, [])
        if not isinstance(value, list) or not all(isinstance(v, str) and v.strip() for v in value):
            errors.append(f"{key}: must be a list of non-empty strings")
            return []
        if required and not value:
            errors.append(f"{key}: must not be empty")
        return list(value)

    cfg: dict[str, Any] = {}
    run_id = raw.get("run_id")
    if not isinstance(run_id, str) or not RUN_ID_RE.match(run_id):
        errors.append("run_id: must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
    cfg["run_id"] = run_id
    cfg["dataset"] = _validate_dataset(
        raw.get("dataset"), workspace, errors, allow_missing=allow_missing_dataset
    )
    cfg["triggers"] = get_str_list("triggers", required=True)
    profile = raw.get("profile")
    if profile is not None and not isinstance(profile, str):
        errors.append("profile: must be a string or null")
    cfg["profile"] = profile
    augmentation = raw.get("augmentation", "none")
    if augmentation not in ("none", "horizontal", "square"):
        errors.append("augmentation: must be none, horizontal or square")
    if augmentation != "none" and not allow_augmentation:
        errors.append("augmentation: this trainer does not support training-time transforms")
    cfg["augmentation"] = augmentation
    base_model = raw.get("base_model")
    if not isinstance(base_model, str) or not base_model.strip():
        errors.append("base_model: must be a non-empty string")
    cfg["base_model"] = base_model
    cfg["train_audio"] = raw.get("train_audio", True)
    if not isinstance(cfg["train_audio"], bool):
        errors.append("train_audio: must be true or false")
    cfg["steps"] = get_int("steps", 2000, 1)
    learning_rate = raw.get("learning_rate", 1e-4)
    if not _is_number(learning_rate) or learning_rate <= 0:
        errors.append("learning_rate: must be a number > 0")
        learning_rate = 1e-4
    cfg["learning_rate"] = float(learning_rate)
    cfg["rank"] = get_int("rank", 16, 1)
    alpha = raw.get("alpha")
    if alpha is None:
        alpha = cfg["rank"]
    elif not _is_int(alpha) or alpha < 1:
        errors.append("alpha: must be an integer >= 1 or null")
        alpha = cfg["rank"]
    cfg["alpha"] = alpha
    resolution = raw.get("resolution", DEFAULT_RESOLUTION)
    if _is_int(resolution):
        resolution = [resolution]
    if (
        not isinstance(resolution, list)
        or not resolution
        or not all(_is_int(r) and r > 0 for r in resolution)
    ):
        errors.append("resolution: must be a positive integer or a non-empty list of them")
        resolution = DEFAULT_RESOLUTION
    cfg["resolution"] = list(resolution)
    cfg["batch_size"] = get_int("batch_size", 1, 1)
    cfg["gradient_accumulation"] = get_int("gradient_accumulation", 1, 1)
    cfg["seed"] = get_int("seed", 42, 0)
    cfg["save_every"] = get_int("save_every", 250, 1)
    cfg["sample_every"] = get_int("sample_every", 250, 0)
    cfg["sample_prompts"] = get_str_list("sample_prompts", required=False)
    cfg["hub"] = _validate_hub(raw.get("hub"), errors)
    token = raw.get("hf_token")
    if token is not None and (not isinstance(token, str) or not token):
        errors.append("hf_token: must be a non-empty string or null")
        token = None
    cfg["hf_token"] = token
    extra = raw.get("extra", {})
    if not isinstance(extra, dict):
        errors.append("extra: must be an object")
        extra = {}
    cfg["extra"] = extra
    cfg["initialization"] = raw.get("initialization")
    if cfg["initialization"] is not None:
        helper = runpy.run_path(str(Path(__file__).resolve().with_name("h3_recipe.py")))
        try:
            helper["validate_initialization"](cfg["initialization"])
        except ValueError as error:
            errors.append(str(error))
    cfg["resume"] = raw.get("resume", False)
    if not isinstance(cfg["resume"], bool):
        errors.append("resume: must be true or false")
    for key in ("regularization", "repa"):  # AI Toolkit only; its launcher checks the contents
        value = raw.get(key)
        if value is not None and not isinstance(value, dict):
            errors.append(f"{key}: must be an object or null")
            value = None
        cfg[key] = value
    cfg.update(_validate_trainer_settings(raw, errors))
    if errors:
        raise ConfigError("; ".join(errors))
    return cfg


def workspace_root() -> Path:
    """``PODAGENT_WORKSPACE`` (default ``/workspace``): where every trainer path has to live."""
    return Path(os.environ.get("PODAGENT_WORKSPACE") or DEFAULT_WORKSPACE).expanduser()


def is_under(value: Any, roots: tuple[Path, ...]) -> bool:
    """True when ``value`` is an absolute path string that resolves under one of ``roots``."""
    if not isinstance(value, str) or not value.startswith("/"):
        return False
    resolved = Path(value).resolve()
    return any(resolved.is_relative_to(root.resolve()) for root in roots)


def is_model_ref(value: Any, roots: tuple[Path, ...]) -> bool:
    """A Hub id (``owner/name`` or ``name``) or an absolute path under one of ``roots``."""
    if not isinstance(value, str) or not value:
        return False
    if value.startswith("/"):
        return is_under(value, roots)
    return bool(MODEL_ID_RE.match(value)) and all(
        segment not in {".", ".."} for segment in value.split("/")
    )


def roots_text(roots: tuple[Path, ...]) -> str:
    return " or ".join(str(root) for root in roots)


def require_path(errors: list[str], label: str, value: Any, roots: tuple[Path, ...]) -> None:
    """Record an error unless ``value`` is an absolute path under one of ``roots``."""
    if not is_under(value, roots):
        errors.append(f"{label}: must be an absolute path under {roots_text(roots)}, got {value!r}")


def require_model_ref(errors: list[str], label: str, value: Any, roots: tuple[Path, ...]) -> None:
    """Record an error unless ``value`` is a Hub id or an absolute path under one of ``roots``."""
    if not is_model_ref(value, roots):
        errors.append(
            f"{label}: must be a Hub id ('owner/name') or an absolute path under "
            f"{roots_text(roots)}, got {value!r}"
        )


def load_run(
    config_path: Path,
    *,
    script_name: str,
    restore_missing_dataset: bool = True,
    allow_augmentation: bool = False,
) -> tuple[Path, dict[str, Any]]:
    """run.json path -> (run directory, validated config). The run directory holds run.json."""
    config_path = config_path.expanduser().resolve()
    raw = json.loads(config_path.read_text(encoding="utf-8"))
    workspace = workspace_root()
    cfg = validate_run_config(
        raw,
        workspace,
        allow_missing_dataset=restore_missing_dataset
        and isinstance(raw, dict)
        and raw.get("resume") is True,
        allow_augmentation=allow_augmentation,
    )
    run_dir = config_path.parent
    restore = runpy.run_path(str(Path(__file__).resolve().with_name("restore_dataset.py")))[
        "restore_dataset"
    ]
    try:
        if restore_missing_dataset:
            restore(cfg, run_dir, workspace)
    except (OSError, ValueError) as error:
        raise ConfigError(str(error)) from error
    cfg = validate_run_config(cfg, workspace, allow_augmentation=allow_augmentation)
    if run_dir.name != cfg["run_id"]:
        say(
            script_name,
            f"note: run directory {run_dir} is not named after run_id {cfg['run_id']!r}",
        )
    return run_dir, cfg


def captioned_files(
    dataset_dir: Path, caption_ext: str, suffixes: frozenset[str], trainer: str
) -> tuple[list[tuple[Path, str]], int]:
    """``(files, skipped)``: each media file with its caption, and how many have no caption text.

    For trainers that read one flat list of files; a dataset with loss masks is refused.
    """
    rules = runpy.run_path(str(Path(__file__).resolve().with_name("training_transforms.py")))
    try:
        rules["reject_unsupported_masks"](dataset_dir, trainer)
    except ValueError as error:
        raise ConfigError(str(error)) from error
    found: list[tuple[Path, str]] = []
    skipped = 0
    for media in sorted(p for p in dataset_dir.rglob("*") if p.is_file()):
        if media.suffix.lower() not in suffixes:
            continue
        sidecar = media.with_suffix("." + caption_ext)
        caption = sidecar.read_text(encoding="utf-8").strip() if sidecar.is_file() else ""
        if caption:
            found.append((media, caption))
        else:
            skipped += 1
    return found, skipped


def deep_merge(base: dict[str, Any], override: dict[str, Any]) -> dict[str, Any]:
    """``base`` updated by ``override``: mappings merge recursively, anything else is replaced."""
    merged = dict(base)
    for key, value in override.items():
        current = merged.get(key)
        if isinstance(current, dict) and isinstance(value, dict):
            merged[key] = deep_merge(current, value)
        else:
            merged[key] = value
    return merged


# YAML: PyYAML when importable (the trainer venvs have it), else the emitter below. The emitter
# writes block style only, quotes every string (JSON escaping is a subset of YAML's double-quoted
# escaping) and formats floats so PyYAML reads them back as floats (``1.0e-05``, never ``1e-05``).

_PLAIN_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_.-]*$")
_RESERVED_KEYS = frozenset({"true", "false", "null", "yes", "no", "on", "off", "y", "n", "~"})


def _yaml_float(value: float) -> str:
    if math.isnan(value):
        return ".nan"
    if math.isinf(value):
        return ".inf" if value > 0 else "-.inf"
    text = repr(value)
    if "e" in text or "E" in text:
        mantissa, _, exponent = text.lower().partition("e")
        if "." not in mantissa:
            mantissa += ".0"
        if exponent[0] not in "+-":
            exponent = "+" + exponent
        return f"{mantissa}e{exponent}"
    if "." not in text:
        text += ".0"
    return text


def _yaml_scalar(value: Any) -> str:
    if value is None:
        return "null"
    if value is True:
        return "true"
    if value is False:
        return "false"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        return _yaml_float(value)
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    raise TypeError(f"cannot write {type(value).__name__} to YAML")


def _yaml_key(key: Any) -> str:
    text = str(key)
    if _PLAIN_KEY_RE.match(text) and text.lower() not in _RESERVED_KEYS:
        return text
    return json.dumps(text, ensure_ascii=False)


def _emit_mapping(node: dict[str, Any], indent: int, lines: list[str]) -> None:
    pad = "  " * indent
    for key, value in node.items():
        label = _yaml_key(key)
        if isinstance(value, dict):
            if value:
                lines.append(f"{pad}{label}:")
                _emit_mapping(value, indent + 1, lines)
            else:
                lines.append(f"{pad}{label}: {{}}")
        elif isinstance(value, list | tuple):
            if value:
                lines.append(f"{pad}{label}:")
                _emit_sequence(list(value), indent + 1, lines)
            else:
                lines.append(f"{pad}{label}: []")
        else:
            lines.append(f"{pad}{label}: {_yaml_scalar(value)}")


def _emit_sequence(node: list[Any], indent: int, lines: list[str]) -> None:
    pad = "  " * indent
    for item in node:
        if isinstance(item, dict | list | tuple):
            if not item:
                lines.append(f"{pad}- {{}}" if isinstance(item, dict) else f"{pad}- []")
                continue
            nested: list[str] = []
            if isinstance(item, dict):
                _emit_mapping(item, indent + 1, nested)
            else:
                _emit_sequence(list(item), indent + 1, nested)
            # the first nested line carries the dash in place of its indentation
            lines.append(f"{pad}- {nested[0][len(pad) + 2 :]}")
            lines.extend(nested[1:])
        else:
            lines.append(f"{pad}- {_yaml_scalar(item)}")


def dump_yaml(data: dict[str, Any]) -> str:
    """Serialise a JSON-shaped mapping as YAML; PyYAML when importable, else the emitter here."""
    try:
        import yaml
    except ImportError:
        yaml = None
    if yaml is not None:
        return yaml.safe_dump(
            data, sort_keys=False, default_flow_style=False, allow_unicode=True, width=1_000_000
        )
    lines: list[str] = []
    _emit_mapping(data, 0, lines)
    return "\n".join(lines) + "\n"


def write_yaml(path: Path, data: dict[str, Any], header: str) -> None:
    path.write_text(header + dump_yaml(data), encoding="utf-8")


# Log scraper. A line (or a \r-separated progress-bar redraw) yields scalars only when a step is
# known: from the same line, or from an earlier one. Lines before the first step (config echoes
# such as ``lr: 0.0001``) are ignored. One value per tag per step.

_NUM = r"[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?"
_SEP = r"[\"']?(?:\s*[=:]\s*|\s+)"
_STEP_TQDM_RE = re.compile(r"(?<![\w/.])(\d+)(?:/\d+|it)\s*\[")
_STEP_WORD_RE = re.compile(r"(?<![\w/])(?:global_)?step[\"']?\s*[=:]?\s*(\d+)\b", re.IGNORECASE)
_LOSS_RE = re.compile(r"(?<!\w)loss" + _SEP + "(" + _NUM + ")", re.IGNORECASE)
_LR_RE = re.compile(r"(?<!\w)(?:lr|learning[_ ]rate)" + _SEP + "(" + _NUM + ")", re.IGNORECASE)
_SCRAPED_TAGS = (("scraped/loss", _LOSS_RE), ("scraped/lr", _LR_RE))
_LINE_SPLIT_RE = re.compile(r"\r\n|\r|\n")


def find_step(line: str) -> int | None:
    """The training step a log line reports: tqdm ``N/M [`` / ``Nit [`` first, then ``step N``."""
    match = _STEP_TQDM_RE.search(line) or _STEP_WORD_RE.search(line)
    return int(match.group(1)) if match else None


class LogScraper:
    """Turns trainer output lines into ``(tag, step, value)`` scalars."""

    def __init__(self) -> None:
        self.last_step: int | None = None
        self.written = 0
        self._last_written: dict[str, int] = {}

    def feed(self, line: str) -> list[tuple[str, int, float]]:
        step = find_step(line)
        if step is not None:
            self.last_step = step
        if self.last_step is None:
            return []
        found: list[tuple[str, int, float]] = []
        for tag, pattern in _SCRAPED_TAGS:
            match = pattern.search(line)
            if match is None or self._last_written.get(tag) == self.last_step:
                continue
            try:
                value = float(match.group(1))
            except ValueError:
                continue
            self._last_written[tag] = self.last_step
            found.append((tag, self.last_step, value))
        self.written += len(found)
        return found


def open_writer(logdir: Path, *, script_name: str) -> Any | None:
    """A ``torch.utils.tensorboard.SummaryWriter`` on ``logdir``, or None when not importable."""
    try:
        from torch.utils.tensorboard import SummaryWriter
    except Exception as exc:  # ImportError, or torch present without tensorboard
        say(
            script_name,
            f"log scraper: torch.utils.tensorboard not importable ({exc}); scalars not written",
        )
        return None
    logdir.mkdir(parents=True, exist_ok=True)
    return SummaryWriter(log_dir=str(logdir), filename_suffix=".scraped")


def _forward_sigterm(proc: subprocess.Popen[bytes]) -> Any:
    """Make SIGTERM to the wrapper terminate the child too; returns the previous handler."""
    if threading.current_thread() is not threading.main_thread():
        return None

    def handler(_signum: int, _frame: Any) -> None:
        with contextlib.suppress(ProcessLookupError):
            proc.terminate()

    return signal.signal(signal.SIGTERM, handler)


def _stop_child(proc: subprocess.Popen[bytes]) -> None:
    """End ``proc`` if it still runs: SIGTERM, ``CHILD_GRACE_SECONDS`` of patience, then SIGKILL."""
    if proc.poll() is not None:
        return
    with contextlib.suppress(ProcessLookupError):
        proc.terminate()
    try:
        proc.wait(timeout=CHILD_GRACE_SECONDS)
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError):
            proc.kill()


def tee(
    argv: list[str],
    *,
    cwd: Path,
    env: dict[str, str],
    out: TextIO,
    scraper: LogScraper | None = None,
    writer: Any | None = None,
) -> int:
    """Run ``argv``, copy its stdout+stderr to ``out`` line by line, scrape, return its exit code.

    ``\\r\\n``, ``\\r`` and ``\\n`` all end a line in the copy. A child killed by signal N
    returns 128+N. When the tee itself fails (``out`` or the event writer raising, say ENOSPC
    on the volume, or an interrupt) the child is stopped before the exception propagates:
    the supervisor files the wrapper's exit as the run's end and frees its GPUs, so a trainer
    must never outlive the wrapper. The child is always reaped.
    """
    proc = subprocess.Popen(
        argv,
        cwd=str(cwd),
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    assert proc.stdout is not None
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
    pending = ""

    def emit(segment: str) -> bool:
        out.write(segment + "\n")
        if scraper is None:
            return False
        scalars = scraper.feed(segment)
        if writer is not None:
            for tag, step, value in scalars:
                writer.add_scalar(tag, value, step)
        return bool(scalars)

    previous = _forward_sigterm(proc)
    try:
        fd = proc.stdout.fileno()
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            pending += decoder.decode(chunk)
            parts = _LINE_SPLIT_RE.split(pending)
            pending = parts.pop()
            added = False
            for segment in parts:
                added = emit(segment) or added
            out.flush()
            if added and writer is not None:
                writer.flush()
        pending += decoder.decode(b"", final=True)
        if pending:
            emit(pending)
        out.flush()
        if writer is not None:
            writer.flush()
    except BaseException:
        _stop_child(proc)
        raise
    finally:
        if previous is not None:
            signal.signal(signal.SIGTERM, previous)
        proc.stdout.close()
        code = proc.wait()
    return 128 - code if code < 0 else code


def child_env(cfg: dict[str, Any]) -> dict[str, str]:
    """The agent's environment plus PYTHONUNBUFFERED and, from run.json, HF_TOKEN. Never argv."""
    env = dict(os.environ)
    env["PYTHONUNBUFFERED"] = "1"
    if cfg.get("hf_token"):
        env["HF_TOKEN"] = cfg["hf_token"]
    return env


def agent_python() -> str:
    """Interpreter for push_lora.py: POD_AGENT_PYTHON, else the agent venv, else this one."""
    candidate = os.environ.get("POD_AGENT_PYTHON") or DEFAULT_AGENT_PYTHON
    return candidate if Path(candidate).exists() else sys.executable


def push_lora_argv(run_dir: Path, cfg: dict[str, Any]) -> list[str]:
    """``push_lora.py --run-dir <run> --repo <id> [--private]`` (POD-SPEC §7.2), sibling script."""
    hub = cfg["hub"]
    script = Path(__file__).resolve().with_name("push_lora.py")
    argv = [agent_python(), str(script), "--run-dir", str(run_dir), "--repo", hub["repo_id"]]
    if hub["private"]:
        argv.append("--private")
    return argv


def checkpoint_uploads(
    run_dir: Path, cfg: dict[str, Any], trainer: str, checkpoint_dirs: list[Path], name: str
) -> contextlib.AbstractContextManager[None]:
    hub = cfg["hub"]
    if hub is None or not checkpoint_dirs:
        return contextlib.nullcontext()
    track = runpy.run_path(str(Path(__file__).resolve().with_name("checkpoint_uploads.py")))[
        "track"
    ]
    return track(
        agent_python(),
        child_env(cfg),
        run_dir,
        cfg["run_id"],
        workspace_root(),
        trainer,
        checkpoint_dirs,
        name,
        hub["repo_id"],
        hub["private"],
    )


def run_trainer(
    cmd: list[str],
    run_dir: Path,
    cfg: dict[str, Any],
    out: TextIO,
    *,
    script_name: str,
    scraper: LogScraper | None = None,
) -> int:
    """Spawn the trainer with tee + scraper into ``<run>/tensorboard``; return its exit code."""
    (run_dir / "output").mkdir(exist_ok=True)
    logdir = run_dir / "tensorboard"
    logdir.mkdir(exist_ok=True)
    active_scraper = scraper if scraper is not None else LogScraper()
    writer = open_writer(logdir, script_name=script_name)
    try:
        code = tee(
            cmd, cwd=run_dir, env=child_env(cfg), out=out, scraper=active_scraper, writer=writer
        )
    finally:
        if writer is not None:
            writer.close()
    say(script_name, f"trainer exited with code {code}; scraped {active_scraper.written} scalars")
    return code


def finish(run_dir: Path, cfg: dict[str, Any], code: int, out: TextIO, *, script_name: str) -> int:
    """After the trainer: push when asked and the run succeeded; pick the exit code."""
    hub = cfg["hub"]
    if hub is None or not hub["push_on_finish"]:
        return code
    if code != 0:
        say(script_name, f"not pushing to {hub['repo_id']}: trainer exited with {code}")
        return code
    cmd = push_lora_argv(run_dir, cfg)
    say(script_name, f"pushing to {hub['repo_id']}: {shlex.join(cmd)}")
    push_code = tee(cmd, cwd=run_dir, env=child_env(cfg), out=out)
    # This marker carries only a fixed outcome; telemetry failure must not fail training.
    marker_name = os.environ.get("PODAGENT_EXPORT_MARKER", "")
    if re.fullmatch(r"\.export-outcome-[0-9a-f]{32}", marker_name):
        with contextlib.suppress(OSError):
            fd = os.open(run_dir / marker_name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as marker:
                marker.write("success" if push_code == 0 else "failed")
    if push_code != 0:
        say(script_name, f"push_lora.py exited with {push_code}")
    return push_code


if __name__ == "__main__":
    import argparse

    argparse.ArgumentParser(description=__doc__).parse_args()
