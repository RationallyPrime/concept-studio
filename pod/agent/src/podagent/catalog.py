"""The service catalog: fixed argv builders over validated params (POD-SPEC §3, §4.1).

Fourteen services, one ``ServiceSpec`` each. Everything a client sends arrives as ``params`` and
passes two checks before anything is built:

1. ``spec.params_model.model_validate(raw)``: shape, patterns and ranges, including the rules
   only one service has (``LtxRunConfig`` checks ``extra.preprocess``, ``MusubiRunConfig``
   ``extra.args``). Pure pydantic; raises
   ``pydantic.ValidationError``.
2. ``validate(params, paths)``: the checks that need the workspace layout (``dataset.path`` under
   ``<workspace>/datasets``, ``logdir`` under ``<workspace>``, local model paths under
   ``<workspace>/models``). Pydantic models never see ``Paths``, so this is a separate step; it
   raises the same ``pydantic.ValidationError`` so the supervisor maps both steps to
   ``invalid_params`` with one ``except``. ``parse_params`` runs both.

Argv builders then place every user value as its own argv element; no shell is involved
anywhere. Secrets (``hf_token``, ``api_key``) travel only through ``env``, never argv, are
stripped from ``run.json`` and the fake-mode argv, and are redacted by ``ServiceParams.public()``.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import runpy
import shutil
import sys
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Any, Literal, NoReturn, TypeVar

from pydantic import (
    AfterValidator,
    BaseModel,
    ConfigDict,
    Field,
    ValidationError,
    ValidationInfo,
    field_validator,
    model_validator,
    with_config,
)
from pydantic_core import InitErrorDetails, PydanticCustomError
from typing_extensions import TypedDict

from . import availability
from .artifacts import resolve_run_file
from .checkpoints import checkpoint_step, latest_checkpoint
from .errors import SECRET_FIELDS, AgentError, InvalidParams
from .ltx_rules import check_preprocess
from .musubi_rules import check_extra as check_musubi_extra
from .settings import Paths, Settings
from .storage import RUN_STATE_FILE, cleanup_datasets
from .telemetry import Telemetry
from .uploads import (
    INSTALLING,
    STAGING_LOCK,
    claim_initialization,
    claim_stage,
    release_stage,
    stage_bytes,
    upload_folder,
)

RUN_ID_PATTERN = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
NAME_PATTERN = RUN_ID_PATTERN  # dataset folder names follow the run-id rule
REPO_ID_PATTERN = r"^[\w.-]+/[\w.-]+$"
MODEL_ID_PATTERN = r"^[\w.-]+(/[\w.-]+)?$"  # Hub id: "owner/name" or a bare "name"
EXTRA_ARG_PATTERN = r"^--[a-z0-9-]+(=[^\s]*)?$"  # shape only; the allowlist below decides
COLUMN_PATTERN = r"^[A-Za-z0-9_][A-Za-z0-9_.-]*$"
CAPTION_EXT_PATTERN = r"^[A-Za-z0-9]{1,16}$"
ANY = -1  # upper bound meaning "any number of GPUs >= the lower bound"
RUN_JSON = "run.json"
MIN_RESOLUTION = 64
MAX_RESOLUTION = 8192
UNSUPPORTED_REGULARIZATION = (
    "Generated regularisation images need a supported model. Provide your own images instead."
)
UNSUPPORTED_REPA = "Representation alignment is not available for this model."
LTX_NO_REGULARIZATION = "regularization/repa are not available on the LTX trainer"
MUSUBI_NO_REGULARIZATION = "regularization/repa are not available on the musubi-tuner trainer"
NO_INITIALIZATION_HERE = "External initial LoRA weights currently support AI Toolkit H3 only"
NO_RESUME_HERE = (
    "This trainer cannot continue a run (its step counter restarts). Use Repeat with more steps."
)
# RunConfig fields that override the model row's recipe; null keeps the recipe's value (POD-SPEC 4.1).
TRAINER_SETTINGS = (
    "caption_dropout",
    "gradient_checkpointing",
    "optimizer",
    "lr_scheduler",
    "lr_warmup_steps",
)
WARMUP_SCHEDULER = "constant_with_warmup"
LTX_TRAINER_SETTINGS = "AI Toolkit settings; set the LTX trainer's own through extra"
MUSUBI_TRAINER_SETTINGS = "AI Toolkit settings; set musubi-tuner's own flags through extra.args"
RECIPE_SETS_THESE = "this model's own recipe sets these; change them through extra"

Port = Annotated[int, Field(ge=1024, le=65535)]
Secret = Annotated[str | None, Field(min_length=1)]
Column = Annotated[str, Field(pattern=COLUMN_PATTERN)]


# --- vLLM extra_args: an allowlist of flags, each with its own value check -------------------
#
# Client strings reach argv only as validated enums or paths under the workspace, and
# ``extra_args`` is no exception: every item is ``--flag`` or ``--flag=value`` for a flag listed
# in ``VLLM_EXTRA_FLAGS``, and the value has to satisfy that flag's check. Flags that would
# override a validated param (--host, --port, --api-key, --served-model-name, --download-dir,
# --max-model-len, ...), make vLLM read local files (--allowed-local-media-path, --chat-template,
# --tokenizer, --hf-overrides, ...) or execute Hub code (--trust-remote-code) are absent on
# purpose; adding a flag here is a reviewable change, not a regex loophole. Each flag may appear
# at most once.

ExtraArgCheck = Callable[[str, str | None], None]


def _switch(flag: str, value: str | None) -> None:
    if value is not None:
        raise ValueError(f"{flag} takes no value")


def _int_arg(low: int, high: int) -> ExtraArgCheck:
    def check(flag: str, value: str | None) -> None:
        if value is None or not re.fullmatch(r"[0-9]{1,12}", value):
            raise ValueError(f"{flag} needs an integer value")
        if not low <= int(value) <= high:
            raise ValueError(f"{flag} must be between {low} and {high}")

    return check


def _float_arg(low: float, high: float) -> ExtraArgCheck:
    def check(flag: str, value: str | None) -> None:
        if value is None or not re.fullmatch(r"[0-9]{1,12}(\.[0-9]{1,6})?", value):
            raise ValueError(f"{flag} needs a number")
        if not low <= float(value) <= high:
            raise ValueError(f"{flag} must be between {low} and {high}")

    return check


def _choice(*options: str) -> ExtraArgCheck:
    allowed = frozenset(options)

    def check(flag: str, value: str | None) -> None:
        if value not in allowed:
            raise ValueError(f"{flag} must be one of {', '.join(sorted(allowed))}")

    return check


def _shaped(pattern: str, description: str) -> ExtraArgCheck:
    def check(flag: str, value: str | None) -> None:
        if value is None or not re.fullmatch(pattern, value):
            raise ValueError(f"{flag} needs {description}")

    return check


# The flag the agent itself adds when the pod sends traces (telemetry.py); not an app extra arg.
VLLM_TRACES_FLAG = "--otlp-traces-endpoint"

VLLM_EXTRA_FLAGS: dict[str, ExtraArgCheck] = {
    # scheduler / memory
    "--enable-prefix-caching": _switch,
    "--no-enable-prefix-caching": _switch,
    "--enable-chunked-prefill": _switch,
    "--no-enable-chunked-prefill": _switch,
    "--enforce-eager": _switch,
    "--async-scheduling": _switch,
    "--disable-custom-all-reduce": _switch,
    "--max-num-batched-tokens": _int_arg(256, 1_048_576),
    "--max-parallel-loading-workers": _int_arg(1, 64),
    "--cpu-offload-gb": _float_arg(0, 512),
    "--block-size": _choice("8", "16", "32", "64", "128"),
    "--kv-cache-dtype": _choice("auto", "fp8", "fp8_e4m3", "fp8_e5m2"),
    # weights (formats that read the model repo only; no loader that takes a path or code)
    "--quantization": _choice(
        "awq", "awq_marlin", "gptq", "gptq_marlin", "fp8", "bitsandbytes", "compressed-tensors"
    ),
    "--load-format": _choice("auto", "safetensors", "pt", "bitsandbytes"),
    "--config-format": _choice("auto", "hf", "mistral"),
    "--tokenizer-mode": _choice("auto", "slow", "mistral"),
    "--generation-config": _choice("auto", "vllm"),
    "--revision": _shaped(r"(?!.*\.\.)[\w.-]+(/[\w.-]+)*", "a Hub revision"),
    # sampling / multimodal
    "--seed": _int_arg(0, 2**31 - 1),
    "--max-logprobs": _int_arg(0, 100),
    "--limit-mm-per-prompt": _shaped(
        r"[a-z]+=[0-9]{1,4}(,[a-z]+=[0-9]{1,4})*", "modality=count[,modality=count]"
    ),
    # logging
    "--disable-log-stats": _switch,
    "--uvicorn-log-level": _choice("debug", "info", "warning", "error", "critical", "trace"),
}

# Switches ``podagent.fakeservice`` understands (exit 3, ignore SIGTERM, leave an orphan). They
# are accepted only when the agent validates in fake mode (``parse_params(..., fake=True)``, i.e.
# validation context ``{"fake": True}``): no real vLLM ever sees them, and a client of a real
# agent gets the same 422 as for any other unknown flag.
FAKE_EXTRA_FLAGS: frozenset[str] = frozenset({"--fail", "--ignore-sigterm", "--orphan"})


def _extra_arg(value: str, info: ValidationInfo) -> str:
    if not re.fullmatch(EXTRA_ARG_PATTERN, value):
        raise ValueError("must look like --flag or --flag=value")
    flag, has_value, raw = value.partition("=")
    check = VLLM_EXTRA_FLAGS.get(flag)
    if check is None and flag in FAKE_EXTRA_FLAGS and bool((info.context or {}).get("fake")):
        check = _switch
    if check is None:
        raise ValueError(f"{flag} is not an allowed vllm flag")
    check(flag, raw if has_value else None)
    return value


ExtraArg = Annotated[str, AfterValidator(_extra_arg)]


# --- value checks shared by the param models --------------------------------------------------


def _token(value: str, field: str) -> str:
    """A single argv-safe token: non-empty, printable, no spaces, not flag-shaped."""
    if not value or not value.isprintable() or " " in value:
        raise ValueError(f"{field} must be a non-empty string without whitespace")
    if value.startswith("-"):
        raise ValueError(f"{field} must not start with '-'")
    return value


def _text(value: str, field: str) -> str:
    """Free text that lands in argv as one element: non-blank, no NUL, not flag-shaped."""
    if not value.strip() or "\x00" in value:
        raise ValueError(f"{field} must be non-blank text")
    if value.startswith("-"):
        raise ValueError(f"{field} must not start with '-'")
    return value


def _abs_path(value: str, field: str) -> str:
    """An absolute path (the workspace check happens in ``validate``)."""
    if not value or not value.isprintable():
        raise ValueError(f"{field} must be a printable path")
    if not value.startswith("/"):
        raise ValueError(f"{field} must be an absolute path")
    return value


def _model_ref(value: str, field: str) -> str:
    """A Hub id (``owner/name`` or ``name``) or an absolute local path."""
    _token(value, field)
    if value.startswith("/"):
        return value
    if not re.fullmatch(MODEL_ID_PATTERN, value) or any(
        segment in {".", ".."} for segment in value.split("/")
    ):
        raise ValueError(
            f"{field} must be a Hub id ('owner/name') or an absolute path under <workspace>/models"
        )
    return value


# --- param models (POD-SPEC §3.1-3.5, §4.1) -----------------------------------------------------


class ServiceParams(BaseModel):
    """Base for every service's params: unknown keys are rejected."""

    model_config = ConfigDict(extra="forbid")

    def public(self) -> dict[str, Any]:
        """The params as the API echoes them: secrets redacted."""
        data = self.model_dump(mode="json")
        for key in SECRET_FIELDS:
            if data.get(key):
                data[key] = "***"
        return data


class VllmParams(ServiceParams):
    model: str
    hf_token: Secret = None
    port: Port = 8000
    max_model_len: int = Field(default=16384, ge=1024)
    gpu_memory_utilization: float = Field(default=0.9, ge=0.1, le=0.99)
    dtype: Literal["auto", "bfloat16", "float16"] = "auto"
    max_num_seqs: int = Field(default=16, ge=1, le=1024)
    served_model_name: str | None = None
    api_key: Secret = None
    extra_args: list[ExtraArg] = []

    @field_validator("model")
    @classmethod
    def _model(cls, value: str) -> str:
        return _model_ref(value, "model")

    @field_validator("served_model_name")
    @classmethod
    def _served(cls, value: str | None) -> str | None:
        return None if value is None else _token(value, "served_model_name")

    @field_validator("extra_args")
    @classmethod
    def _extra_args_unique(cls, value: list[str]) -> list[str]:
        flags = [item.partition("=")[0] for item in value]
        repeated = sorted({flag for flag in flags if flags.count(flag) > 1})
        if repeated:
            raise ValueError(f"extra_args repeats {', '.join(repeated)}")
        return value


class TensorboardParams(ServiceParams):
    """No port: TensorBoard always listens on the catalog's port, which the agent proxies."""

    logdir: str | None = None  # default: <workspace>/runs

    @field_validator("logdir")
    @classmethod
    def _logdir(cls, value: str | None) -> str | None:
        return None if value is None else _abs_path(value, "logdir")


class DatasetRef(BaseModel):
    model_config = ConfigDict(extra="forbid")

    path: str
    caption_ext: str = Field(default="txt", pattern=CAPTION_EXT_PATTERN)

    @field_validator("path")
    @classmethod
    def _path(cls, value: str) -> str:
        return _abs_path(value, "dataset.path")


class HubTarget(BaseModel):
    model_config = ConfigDict(extra="forbid")

    repo_id: str = Field(pattern=REPO_ID_PATTERN)
    private: bool = True
    push_on_finish: bool = False


class Initialization(BaseModel):
    model_config = ConfigDict(extra="forbid")
    name: str = Field(pattern=NAME_PATTERN)
    lora_sha256: str = Field(pattern=r"^[0-9a-f]{64}$")
    recipe_sha256: str = Field(pattern=r"^[0-9a-f]{64}$")


class RegularizationGeneration(BaseModel):
    model_config = ConfigDict(extra="forbid")

    steps: int
    guidance_scale: float
    seed: int


class GeneratedRegularization(BaseModel):
    """A set drawn on the pod by the base model from the subject captions (regularization.py).

    ``captions`` (image key to text) is what the app's captioner wrote for the drawn pictures; the
    app sends the block without it to ``draw-regularization`` and with it to the trainer.
    """

    model_config = ConfigDict(extra="forbid")

    source: Literal["generate"]
    images: int
    weight: float
    class_nouns: dict[str, str]
    generation: RegularizationGeneration
    captions: dict[str, str] = {}

    @field_validator("class_nouns")
    @classmethod
    def _class_nouns(cls, value: dict[str, str]) -> dict[str, str]:
        if any(not trigger.strip() or not noun.strip() for trigger, noun in value.items()):
            raise ValueError("class_nouns must map each trigger to non-blank text")
        return {trigger: noun.strip() for trigger, noun in value.items()}


class FolderRegularization(BaseModel):
    """A set already on this storage under ``<workspace>/datasets`` (images and sidecar captions)."""

    model_config = ConfigDict(extra="forbid")

    source: Literal["folder"]
    path: str
    weight: float

    @field_validator("path")
    @classmethod
    def _path(cls, value: str) -> str:
        return _abs_path(value, "regularization.path")


Regularization = Annotated[
    GeneratedRegularization | FolderRegularization, Field(discriminator="source")
]


class Repa(BaseModel):
    """Representation alignment: the AI Toolkit ``repa`` block, every value explicit."""

    model_config = ConfigDict(extra="forbid")

    encoder: str
    block_index: int
    weight: float
    projector: str
    projector_dim: int
    encoder_resolution: int

    @field_validator("encoder")
    @classmethod
    def _encoder(cls, value: str) -> str:
        return _model_ref(value, "repa.encoder")


def _resolution(value: int | list[int]) -> int | list[int]:
    sizes = [value] if isinstance(value, int) else value
    if not sizes:
        raise ValueError("resolution must be an int or a non-empty list of ints")
    if any(size < MIN_RESOLUTION or size > MAX_RESOLUTION for size in sizes):
        raise ValueError(f"resolution must be between {MIN_RESOLUTION} and {MAX_RESOLUTION}")
    return value


class DrawRegularizationParams(ServiceParams):
    """Draw the pictures of a generated regularisation set before the run (regularization.py).

    ``run_id`` names the drawing's own run directory, never the training run's.
    """

    run_id: str = Field(pattern=RUN_ID_PATTERN)
    dataset: DatasetRef
    base_model: str
    hf_token: Secret = None
    resolution: int | list[int] = [512, 768, 1024]
    regularization: GeneratedRegularization

    @field_validator("base_model")
    @classmethod
    def _base_model(cls, value: str) -> str:
        return _model_ref(value, "base_model")

    @field_validator("resolution")
    @classmethod
    def _resolution(cls, value: int | list[int]) -> int | list[int]:
        return _resolution(value)


class RunConfig(ServiceParams):
    """The trainer run config (POD-SPEC §4.1); params of both trainer services."""

    run_id: str = Field(pattern=RUN_ID_PATTERN)
    dataset: DatasetRef
    triggers: list[str] = Field(min_length=1)
    profile: str | None = None
    base_model: str
    train_audio: bool = Field(default=True, strict=True)
    steps: int = Field(default=2000, ge=1)
    learning_rate: float = Field(default=1e-4, gt=0, le=1)
    rank: int = Field(default=16, ge=1)
    alpha: int | None = Field(default=None, ge=1)  # None -> rank
    resolution: int | list[int] = [512, 768, 1024]
    batch_size: int = Field(default=1, ge=1)
    gradient_accumulation: int = Field(default=1, ge=1)
    seed: int = Field(default=42, ge=0)
    save_every: int = Field(default=250, ge=1)
    sample_every: int = Field(default=250, ge=0)  # 0 disables samples
    sample_prompts: list[str] = []
    hub: HubTarget | None = None
    hf_token: Secret = None
    extra: Mapping[str, Any] = {}
    resume: bool = False
    initialization: Initialization | None = None
    regularization: Regularization | None = None
    repa: Repa | None = None
    augmentation: Literal["none", "horizontal", "square"] | None = None
    caption_dropout: float | None = Field(default=None, ge=0, le=1)
    gradient_checkpointing: bool | None = None
    optimizer: str | None = Field(default=None, pattern=r"^[A-Za-z0-9_]{1,32}$")
    lr_scheduler: Literal["constant", "constant_with_warmup", "cosine"] | None = None
    lr_warmup_steps: int | None = Field(default=None, ge=0)

    @field_validator("triggers")
    @classmethod
    def _triggers(cls, value: list[str]) -> list[str]:
        cleaned = [trigger.strip() for trigger in value]
        if any(not trigger for trigger in cleaned):
            raise ValueError("triggers must be non-empty strings")
        return cleaned

    @field_validator("profile")
    @classmethod
    def _profile(cls, value: str | None) -> str | None:
        return None if value is None else _token(value, "profile")

    @field_validator("base_model")
    @classmethod
    def _base_model(cls, value: str) -> str:
        return _model_ref(value, "base_model")

    @field_validator("resolution")
    @classmethod
    def _resolution(cls, value: int | list[int]) -> int | list[int]:
        return _resolution(value)

    @field_validator("sample_prompts")
    @classmethod
    def _sample_prompts(cls, value: list[str]) -> list[str]:
        if any(not prompt.strip() for prompt in value):
            raise ValueError("sample_prompts must be non-empty strings")
        return value

    def trainer_settings(self) -> list[str]:
        """The ``TRAINER_SETTINGS`` this config sets rather than leaving to the model's recipe."""
        return [key for key in TRAINER_SETTINGS if getattr(self, key) is not None]

    @model_validator(mode="after")
    def _alpha_defaults_to_rank(self) -> RunConfig:
        if self.alpha is None:
            self.alpha = self.rank
        return self

    @model_validator(mode="after")
    def _class_nouns_name_every_trigger(self) -> RunConfig:
        if isinstance(self.regularization, GeneratedRegularization):
            nouns = set(self.regularization.class_nouns)
            problems = [f"missing {t}" for t in self.triggers if t not in nouns]
            problems += [f"unknown {t}" for t in sorted(nouns - set(self.triggers))]
            if problems:
                raise ValueError(
                    "regularization.class_nouns must name every trigger and no other ("
                    + ", ".join(problems)
                    + ")"
                )
        return self


def _ltx_preprocess(value: Any) -> Any:
    try:
        check_preprocess(value)
    except ValueError as error:
        raise PydanticCustomError("preprocess_args", "{reason}", {"reason": str(error)}) from None
    return value


@with_config(ConfigDict(extra="allow"))
class LtxExtra(TypedDict, total=False):
    """``extra`` for LTX: free-form like every trainer's, except the one key the wrapper reads."""

    preprocess: Annotated[Any, AfterValidator(_ltx_preprocess)]


class LtxRunConfig(RunConfig):
    """``RunConfig`` for ``trainer-ltx``: ``extra.preprocess`` must pass the shared allowlist
    (``ltx_rules.py``, which the isolated wrapper loads too), so a bad flag is a 422 before any
    run directory exists."""

    # Narrowing the inherited field is how pydantic validates `extra.preprocess` in place (errors
    # at ["extra", "preprocess"]); nothing assigns `extra` after validation.
    extra: LtxExtra = {}  # ty: ignore[invalid-mutable-override]

    @model_validator(mode="after")
    def _ai_toolkit_only(self) -> LtxRunConfig:
        if self.regularization is not None or self.repa is not None:
            raise ValueError(LTX_NO_REGULARIZATION)
        if self.augmentation is not None:
            raise ValueError("LTX does not support training-time augmentation")
        settings = self.trainer_settings()
        if settings:
            raise ValueError(", ".join(settings) + ": " + LTX_TRAINER_SETTINGS)
        return self


def _musubi_extra(value: Any) -> Any:
    try:
        check_musubi_extra(value)
    except ValueError as error:
        raise PydanticCustomError("musubi_extra", "{reason}", {"reason": str(error)}) from None
    return value


class MusubiRunConfig(RunConfig):
    """``RunConfig`` for ``trainer-musubi``: ``extra`` holds only ``args``, checked against the shared
    rules (``musubi_rules.py``, which the isolated wrapper loads too); the model row's recipe is the
    rest, so the AI Toolkit fields are refused."""

    extra: Annotated[Mapping[str, Any], AfterValidator(_musubi_extra)] = {}

    @model_validator(mode="after")
    def _musubi_only(self) -> MusubiRunConfig:
        if self.regularization is not None or self.repa is not None:
            raise ValueError(MUSUBI_NO_REGULARIZATION)
        if self.augmentation is not None:
            raise ValueError("musubi-tuner does not support training-time augmentation")
        if self.initialization is not None:
            raise ValueError(NO_INITIALIZATION_HERE)
        settings = self.trainer_settings()
        if settings:
            raise ValueError(", ".join(settings) + ": " + MUSUBI_TRAINER_SETTINGS)
        return self


class PullDatasetParams(ServiceParams):
    repo_id: str | None = Field(default=None, pattern=REPO_ID_PATTERN)
    local_name: str | None = Field(default=None, pattern=NAME_PATTERN)
    name: str | None = Field(default=None, pattern=NAME_PATTERN)  # default: the repo name
    split: str = "train"
    revision: str | None = None
    image_column: Column = "image"
    caption_column: Column = "caption"
    id_column: Column | None = None
    hf_token: Secret = None
    only_metadata: bool = False

    @field_validator("split")
    @classmethod
    def _split(cls, value: str) -> str:
        return _token(value, "split")

    @field_validator("revision")
    @classmethod
    def _revision(cls, value: str | None) -> str | None:
        return None if value is None else _token(value, "revision")

    @model_validator(mode="after")
    def _name_defaults_to_repo_name(self) -> PullDatasetParams:
        match self.repo_id, self.local_name:
            case str() as repo_id, None:
                candidate = repo_id.rsplit("/", 1)[1]
            case None, str() as local_name:
                candidate = local_name
            case _:
                raise ValueError("Exactly one of repo_id or local_name is required")
        if self.local_name is not None and (
            not self.only_metadata or self.revision is not None or self.hf_token is not None
        ):
            raise ValueError(
                "Local mode requires only_metadata and accepts no Hub revision or token"
            )
        if self.name is None:
            if not re.fullmatch(NAME_PATTERN, candidate):
                raise ValueError(
                    f"repo name {candidate!r} is not a valid dataset folder name; pass 'name'"
                )
            self.name = candidate
        return self


class UpscaleMediaParams(ServiceParams):
    """Upscale and restore the images and clips staged under ``uploads/<upload>`` (upscale_media.py).

    ``resolution`` is the short side of every result and ``max_resolution`` caps its longer side.
    ``model`` names the SeedVR2 size; the script maps it to the FP16 weights.
    """

    run_id: str = Field(pattern=RUN_ID_PATTERN)
    upload: str = Field(pattern=NAME_PATTERN)
    hf_token: Secret = None
    model: Literal["3b", "7b"] = "3b"
    resolution: int = Field(default=1024, ge=256, le=4096)
    max_resolution: int = Field(default=2048, ge=256, le=MAX_RESOLUTION)
    seed: int = Field(default=42, ge=0, le=2**31 - 1)

    @model_validator(mode="after")
    def _longer_side_holds_short_side(self) -> UpscaleMediaParams:
        if self.max_resolution < self.resolution:
            raise ValueError("max_resolution must be at least resolution")
        return self


class ReferenceAssetParams(ServiceParams):
    """Build MiniMax H3 RefPack and v5 RefMod assets from staged media (build_reference_asset.py)."""

    run_id: str = Field(pattern=RUN_ID_PATTERN)
    upload: str = Field(pattern=NAME_PATTERN)
    hf_token: Secret = None


class PushLoraParams(ServiceParams):
    run_id: str = Field(pattern=RUN_ID_PATTERN)
    repo_id: str = Field(pattern=REPO_ID_PATTERN)
    private: bool = True
    include_samples: bool = True
    all_checkpoints: bool = False
    commit_message: str | None = None
    hf_token: Secret = None

    @field_validator("commit_message")
    @classmethod
    def _commit_message(cls, value: str | None) -> str | None:
        return None if value is None else _text(value, "commit_message")


class StyleReferences(BaseModel):
    """Frozen class-style reference images uploaded for a report generation batch."""

    model_config = ConfigDict(extra="forbid")
    upload: str = Field(pattern=NAME_PATTERN)
    groups: dict[str, list[str]]

    @field_validator("groups")
    @classmethod
    def _groups(cls, groups: dict[str, list[str]]) -> dict[str, list[str]]:
        if not groups or any(not trigger.strip() or not files for trigger, files in groups.items()):
            raise ValueError("style reference groups need a concept and at least one image")
        for files in groups.values():
            for name in files:
                if (
                    not name
                    or any(char in name for char in ("/", "\\", "\0"))
                    or Path(name).suffix.lower() not in {".png", ".jpg", ".jpeg", ".webp"}
                ):
                    raise ValueError("style references must name uploaded image basenames")
        return groups


class PortableGenerationSource(BaseModel):
    """A finished run brought from this Mac or its published model repository."""

    config: dict[str, Any]
    upload: str | None = Field(default=None, pattern=NAME_PATTERN)
    repo: str | None = Field(default=None, pattern=REPO_ID_PATTERN)

    @model_validator(mode="after")
    def _one_location(self) -> PortableGenerationSource:
        if (self.upload is None) == (self.repo is None):
            raise ValueError("Choose an uploaded or published comparison source")
        if any(key in self.config for key in SECRET_FIELDS):
            raise ValueError("Saved comparison settings must not contain credentials")
        return self


class GenerationParams(ServiceParams):
    """One matched base/LoRA batch, from retained, uploaded or published weights."""

    run_id: str = Field(pattern=RUN_ID_PATTERN)
    source_run_id: str = Field(pattern=RUN_ID_PATTERN)
    hf_token: Secret = None
    checkpoint: str = Field(min_length=1)
    source: PortableGenerationSource | None = None
    prompts: list[str] = Field(min_length=1, max_length=6)
    seeds: list[Annotated[int, Field(ge=0, le=2**32 - 1)]] = Field(min_length=1, max_length=4)
    width: int = Field(default=512, ge=64, le=2048, multiple_of=32)
    height: int = Field(default=512, ge=64, le=2048, multiple_of=32)
    inference_steps: int = Field(default=20, ge=1, le=100)
    guidance_scale: float = Field(default=4, ge=0, le=20)
    num_frames: int = Field(default=1, ge=1, le=257)
    frame_rate: float = Field(default=24, gt=0, le=60)
    style_references: StyleReferences | None = None

    @field_validator("checkpoint")
    @classmethod
    def _checkpoint(cls, value: str) -> str:
        if any(part in {"", ".", ".."} for part in value.split("/")) or "\x00" in value:
            raise ValueError("checkpoint must be a relative safetensors path")
        if not value.endswith(".safetensors"):
            raise ValueError("checkpoint must be a safetensors file")
        return value

    @field_validator("prompts")
    @classmethod
    def _prompts(cls, value: list[str]) -> list[str]:
        if any(not p.strip() or "\x00" in p or "--" in p or len(p) > 4000 for p in value):
            raise ValueError(
                "prompts must be non-blank, at most 4000 characters and contain no '--' overrides"
            )
        return value

    @model_validator(mode="after")
    def _distinct_run(self) -> GenerationParams:
        if self.run_id == self.source_run_id:
            raise ValueError("generation must have its own run_id")
        return self


# --- the second validation step: checks that need the workspace layout --------------------------


def _check_under(
    errors: list[InitErrorDetails],
    loc: tuple[str | int, ...],
    value: str,
    root: Path,
    *,
    strict: bool,
) -> None:
    """Record an error unless ``value`` resolves under ``root`` (strictly below when ``strict``)."""
    resolved = Path(value).resolve()
    root_resolved = root.resolve()
    inside = resolved.is_relative_to(root_resolved) and (not strict or resolved != root_resolved)
    if not inside:
        errors.append(
            {
                "type": PydanticCustomError(
                    "path_outside_workspace",
                    "{path} must resolve under {root}",
                    {"path": value, "root": str(root)},
                ),
                "loc": loc,
                "input": value,
            }
        )


# Keys the launch wrappers write into the native trainer config from the run directory and the
# dataset. ``extra`` is deep-merged last and could redirect them; the wrappers re-check the
# merged document, and this walk refuses the same values at the API (422) before run.json is
# written. Any value under these names, at any depth of ``extra``, must be an absolute path
# under the workspace (a Hub id is fine for the model keys).
EXTRA_PATH_KEYS: frozenset[str] = frozenset(
    {
        "training_folder",  # ai-toolkit: checkpoints
        "log_dir",  # ai-toolkit: native event files
        "folder_path",  # ai-toolkit: datasets[*]
        "output_dir",  # ltx
        "preprocessed_data_root",  # ltx: data
        "load_checkpoint",  # ltx: model (resume)
    }
)
EXTRA_MODEL_KEYS: frozenset[str] = frozenset({"name_or_path", "model_source"})


def _check_extra_path(
    errors: list[InitErrorDetails], loc: tuple[str | int, ...], value: Any, root: Path
) -> None:
    if isinstance(value, str) and value.startswith("/"):
        _check_under(errors, loc, value, root, strict=False)
        return
    errors.append(
        {
            "type": PydanticCustomError(
                "path_outside_workspace",
                "{path} must be an absolute path under {root}",
                {"path": value, "root": str(root)},
            ),
            "loc": loc,
            "input": value,
        }
    )


def _check_extra_model_ref(
    errors: list[InitErrorDetails], loc: tuple[str | int, ...], value: Any, root: Path
) -> None:
    if isinstance(value, str) and value.startswith("/"):
        _check_under(errors, loc, value, root, strict=False)
        return
    try:
        if not isinstance(value, str):
            raise ValueError("model reference must be a string")
        _model_ref(value, ".".join(str(part) for part in loc))
    except ValueError as error:
        errors.append(
            {
                "type": PydanticCustomError("model_ref", "{reason}", {"reason": str(error)}),
                "loc": loc,
                "input": value,
            }
        )


def _check_extra_paths(
    errors: list[InitErrorDetails], node: Any, loc: tuple[str | int, ...], root: Path
) -> None:
    """Walk ``extra`` and check every path-bearing key it sets (see ``EXTRA_PATH_KEYS``)."""
    if isinstance(node, dict):
        for key, value in node.items():
            here = (*loc, key)
            if key in EXTRA_PATH_KEYS and value is not None:
                _check_extra_path(errors, here, value, root)
            elif key in EXTRA_MODEL_KEYS:
                _check_extra_model_ref(errors, here, value, root)
            _check_extra_paths(errors, value, here, root)
    elif isinstance(node, list):
        for index, item in enumerate(node):
            _check_extra_paths(errors, item, (*loc, index), root)


def _check_regularization_folder(
    errors: list[InitErrorDetails], params: RunConfig, folder: FolderRegularization, paths: Paths
) -> None:
    """A provided set: a directory under datasets/ that is not the subject dataset, nor holds it
    or sits in it (the trainer scans folders recursively, so either would mix the two sets)."""
    loc = ("regularization", "path")
    before = len(errors)
    _check_under(errors, loc, folder.path, paths.datasets, strict=True)
    if len(errors) > before:
        return

    def refuse(reason: str) -> None:
        errors.append(
            {
                "type": PydanticCustomError("regularization_path", "{reason}", {"reason": reason}),
                "loc": loc,
                "input": folder.path,
            }
        )

    resolved, dataset = Path(folder.path).resolve(), Path(params.dataset.path).resolve()
    if not resolved.is_dir():
        refuse(f"{folder.path} is not a directory")
    elif (
        resolved == dataset or resolved.is_relative_to(dataset) or dataset.is_relative_to(resolved)
    ):
        refuse("must be a different folder from dataset.path, not inside it and not holding it")


def validate(params: ServiceParams, paths: Paths) -> None:
    """Path checks against the workspace; raises ``pydantic.ValidationError`` like step 1."""
    errors: list[InitErrorDetails] = []
    if isinstance(params, RunConfig):
        _check_under(errors, ("dataset", "path"), params.dataset.path, paths.datasets, strict=True)
        if params.base_model.startswith("/"):
            _check_under(errors, ("base_model",), params.base_model, paths.models, strict=True)
        _check_extra_paths(errors, params.extra, ("extra",), paths.workspace)
        if isinstance(params.regularization, FolderRegularization):
            _check_regularization_folder(errors, params, params.regularization, paths)
        if params.repa is not None and params.repa.encoder.startswith("/"):
            _check_under(
                errors, ("repa", "encoder"), params.repa.encoder, paths.workspace, strict=True
            )
    elif isinstance(params, DrawRegularizationParams):
        _check_under(errors, ("dataset", "path"), params.dataset.path, paths.datasets, strict=True)
        if params.base_model.startswith("/"):
            _check_under(errors, ("base_model",), params.base_model, paths.models, strict=True)
    elif isinstance(params, TensorboardParams):
        if params.logdir is not None:
            _check_under(errors, ("logdir",), params.logdir, paths.workspace, strict=False)
    elif isinstance(params, VllmParams) and params.model.startswith("/"):
        _check_under(errors, ("model",), params.model, paths.models, strict=True)
    if errors:
        raise ValidationError.from_exception_data(type(params).__name__, errors)


def parse_params(
    name: str, raw: Mapping[str, Any], paths: Paths, *, fake: bool = False
) -> ServiceParams:
    """Both validation steps for service ``name``; ``KeyError`` for an unknown name.

    ``fake`` is the agent's fake mode: it only unlocks ``FAKE_EXTRA_FLAGS`` for vllm.
    """
    model = CATALOG[name].params_model
    params = model.model_validate(dict(raw), context={"fake": fake})
    validate(params, paths)
    if isinstance(params, RunConfig):
        _validate_training_start(name, params, paths)
    elif isinstance(params, GenerationParams):
        _validate_generation(name, params, paths)
    elif isinstance(params, DrawRegularizationParams):
        _validate_draw(params, paths)
    elif isinstance(params, UpscaleMediaParams):
        _validate_upscale(params, paths)
    elif isinstance(params, ReferenceAssetParams):
        _validate_reference_asset(params, paths)
    return params


def _invalid(
    model: (
        RunConfig
        | GenerationParams
        | DrawRegularizationParams
        | UpscaleMediaParams
        | ReferenceAssetParams
    ),
    reason: str,
    loc: tuple[str, ...] = ("run_id",),
) -> NoReturn:
    raise ValidationError.from_exception_data(
        type(model).__name__,
        [
            {
                "type": PydanticCustomError("run_state", "{reason}", {"reason": reason}),
                "loc": loc,
                "input": model.run_id,
            }
        ],
    )


def _h3_rules(paths: Paths) -> dict[str, Any]:
    script = paths.scripts / "h3_recipe.py"
    if not script.is_file():
        script = Path(__file__).resolve().parents[3] / "scripts/h3_recipe.py"
    return runpy.run_path(str(script))


def _model_table(paths: Paths) -> dict[str, Any]:
    """``scripts/model_table.py``'s namespace: the lookups over the model table.

    Loaded the way ``_h3_rules`` loads its file (the image copy, else the checkout), because the
    wrapper scripts load the same file with runpy and the agent must read one table, not two.
    """
    script = paths.scripts / "model_table.py"
    if not script.is_file():
        script = Path(__file__).resolve().parents[3] / "scripts/model_table.py"
    return runpy.run_path(str(script))


def _run_row(table: dict[str, Any], base_model: Any, trainer: str) -> dict[str, Any] | None:
    """Resolve the run's pairing, including its trainer-specific hooks."""
    return table["exact_row"](base_model, trainer)


def _row_hook(table: dict[str, Any], row: dict[str, Any] | None, concern: str) -> str | None:
    return table["hook"](row, concern) if row is not None else None


def _validate_regularization_and_repa(name: str, params: RunConfig, paths: Paths) -> None:
    """The model-dependent rules for ``regularization`` and ``repa`` (POD-SPEC 4.1).

    The model row declares generated/folder support; ``repa`` needs a row that offers it. The
    launcher keeps its own copy of these rules.
    """
    table = _model_table(paths)
    row = table["exact_row"](params.base_model, name.removeprefix("trainer-"))
    if params.regularization is not None and not table["supports_regularization"](
        row, params.regularization.source
    ):
        _invalid(params, UNSUPPORTED_REGULARIZATION, ("regularization",))
    if params.repa is not None and (row is None or not row.get("repa")):
        _invalid(params, UNSUPPORTED_REPA, ("repa",))


def _validate_draw(params: DrawRegularizationParams, paths: Paths) -> None:
    """A new run directory, and a model whose row offers generated regularisation images."""
    if paths.run_dir(params.run_id).exists():
        _invalid(params, "Choose a new run_id; existing outputs are kept")
    table = _model_table(paths)
    row = table["exact_row"](params.base_model, "aitoolkit")
    if row is None or not table["supports_regularization"](row, "generate"):
        _invalid(params, UNSUPPORTED_REGULARIZATION, ("regularization",))


def _reference_asset_rules(paths: Paths) -> dict[str, Any]:
    script = paths.scripts / "build_reference_asset.py"
    if not script.is_file():
        script = Path(__file__).resolve().parents[3] / "scripts/build_reference_asset.py"
    return runpy.run_path(str(script))


def _validate_reference_asset(params: ReferenceAssetParams, paths: Paths) -> None:
    """A new run directory, and a finished stage holding a valid manifest.json and its media."""
    if paths.run_dir(params.run_id).exists():
        _invalid(params, "Choose a new run_id; existing outputs are kept")
    try:
        folder = upload_folder(paths, params.upload)
        stage_bytes(folder)
    except AgentError as error:
        _invalid(params, error.message, ("upload",))
    files = [p.name for p in folder.iterdir()] if folder.is_dir() else []
    if not files:
        _invalid(params, "Upload manifest.json and reference media first", ("upload",))
    if any(name.endswith(".part") or name == INSTALLING for name in files):
        _invalid(params, "Wait for every upload to finish", ("upload",))
    manifest_path = folder / "manifest.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        _invalid(params, "Upload manifest.json before building reference assets", ("upload",))
    try:
        raw = json.loads(manifest_path.read_text(encoding="utf-8"))
        _reference_asset_rules(paths)["validate_manifest"](raw, input_dir=folder)
    except (OSError, json.JSONDecodeError, ValueError) as error:
        _invalid(params, str(error), ("upload",))


def _validate_upscale(params: UpscaleMediaParams, paths: Paths) -> None:
    """A new run directory, and a finished upload holding at least one image or clip."""
    if paths.run_dir(params.run_id).exists():
        _invalid(params, "Choose a new run_id; existing outputs are kept")
    try:
        folder = upload_folder(paths, params.upload)
        stage_bytes(folder)
    except AgentError as error:
        _invalid(params, error.message, ("upload",))
    files = [p.name for p in folder.iterdir()] if folder.is_dir() else []
    if not files:
        _invalid(params, "Upload the images and clips to upscale first", ("upload",))
    if any(name.endswith(".part") or name == INSTALLING for name in files):
        _invalid(params, "Wait for every upload to finish", ("upload",))


def _validate_training_start(name: str, params: RunConfig, paths: Paths) -> None:
    run_dir = paths.run_dir(params.run_id)
    previous = run_dir / RUN_JSON
    if params.regularization is not None or params.repa is not None:
        _validate_regularization_and_repa(name, params, paths)
    settings = params.trainer_settings()
    if settings:
        table = _model_table(paths)
        row = table["exact_row"](params.base_model, name.removeprefix("trainer-"))
        if _row_hook(table, row, "trainer_config") is not None:
            _invalid(params, ", ".join(settings) + ": " + RECIPE_SETS_THESE, (settings[0],))
        # The schedule the run trains with: its own, else the row's, else ai-toolkit's default.
        scheduler = params.lr_scheduler or (row or {}).get("recipe", {}).get("lr_scheduler")
        if params.lr_warmup_steps is not None and (scheduler or "constant") != WARMUP_SCHEDULER:
            reason = f"lr_warmup_steps: needs lr_scheduler {WARMUP_SCHEDULER}"
            _invalid(params, reason, ("lr_warmup_steps",))
    if params.initialization is not None:
        # External weights warm-start only a model whose row names a native_recipe hook, on the
        # trainer that row belongs to; the hook supplies the rules that read them.
        table = _model_table(paths)
        row = table["exact_row"](params.base_model, name.removeprefix("trainer-"))
        recipe_hook = _row_hook(table, row, "native_recipe")
        if recipe_hook is None:
            _invalid(
                params, "External initialization currently supports MiniMax-H3 AI Toolkit runs"
            )
        rules = _NATIVE_RECIPE_RULES[recipe_hook](paths)
        if not params.resume:
            if run_dir.exists():
                _invalid(params, "External weights initialize a NEW run_id, never an existing run")
            try:
                rules["read_initialization"](
                    upload_folder(paths, params.initialization.name),
                    params.initialization.model_dump(),
                    params.rank,
                )
            except (OSError, ValueError, AgentError) as error:
                _invalid(params, str(error))
    if not params.resume:
        # Preserve the existing start/restart contract. The native Resume action opts into
        # stricter checkpoint/settings validation; Repeat always allocates a new run_id.
        return
    if not _model_table(paths)["trainer_resumes"](name.removeprefix("trainer-")):
        _invalid(params, NO_RESUME_HERE, ("resume",))
    if not previous.is_file():
        _invalid(params, "No saved run to resume on this storage")
    old = type(params).model_validate_json(previous.read_text())
    immutable = (
        "dataset",
        "triggers",
        "profile",
        "base_model",
        "train_audio",
        "learning_rate",
        "rank",
        "alpha",
        "resolution",
        "batch_size",
        "gradient_accumulation",
        "seed",
        "extra",
        "initialization",
        "regularization",
        "repa",
        *TRAINER_SETTINGS,
    )
    changed = [key for key in immutable if getattr(old, key) != getattr(params, key)]
    if changed:
        _invalid(
            params,
            "Resume preserves the saved settings. Use Repeat to change: " + ", ".join(changed),
        )
    trainer = name.removeprefix("trainer-")
    if trainer == "aitoolkit" and ("training_folder" in params.extra or "config" in params.extra):
        _invalid(
            params,
            "Resume supports the wrapper's default checkpoint layout. Use Repeat for custom layouts.",
        )
    if trainer == "ltx":
        model = params.extra.get("model")
        checkpoints = params.extra.get("checkpoints")
        if (isinstance(model, dict) and "load_checkpoint" in model) or (
            isinstance(checkpoints, dict) and checkpoints.get("no_resume") not in (False, None)
        ):
            _invalid(
                params,
                "Resume requires the latest native checkpoint and training state. "
                "Use Repeat for load_checkpoint or no_resume overrides.",
            )
    try:
        latest = latest_checkpoint(run_dir, trainer, params.run_id)
        if latest is None:
            raise ValueError("No trainer checkpoint is available to resume")
        step = checkpoint_step(latest, trainer)
    except (OSError, ValueError, AgentError) as error:
        _invalid(params, str(error))
    if params.steps <= step:
        _invalid(params, f"Resume steps must exceed the saved checkpoint step {step}")
    helper = paths.scripts / "restore_dataset.py"
    if not helper.is_file():
        helper = Path(__file__).resolve().parents[3] / "scripts" / "restore_dataset.py"
    try:
        runpy.run_path(str(helper))["restore_arguments"](
            params.model_dump(), run_dir, paths.workspace
        )
    except (OSError, ValueError) as error:
        _invalid(params, f"Cannot restore Resume inputs: {error}")


def _generation_source(
    params: GenerationParams, paths: Paths
) -> tuple[dict[str, Any], Path | None]:
    if params.source is not None:
        cfg = params.source.config
        if cfg.get("run_id") != params.source_run_id:
            _invalid(params, "The saved comparison settings belong to another run")
        if params.source.upload is None:
            return cfg, None  # The stoppable generation child fetches the published files.
        folder = upload_folder(paths, params.source.upload)
        stage_bytes(folder)
        checkpoint = folder / "comparison-lora.safetensors"
        if checkpoint.is_symlink() or not checkpoint.is_file() or checkpoint.stat().st_size == 0:
            _invalid(params, "Upload the saved LoRA before generating its comparison")
        return cfg, checkpoint
    source = paths.run_dir(params.source_run_id)
    try:
        cfg = json.loads((source / RUN_JSON).read_text())
        checkpoint = resolve_run_file(params.source_run_id, source, params.checkpoint)
    except (OSError, ValueError, AgentError) as error:
        _invalid(params, f"The source run or checkpoint is unavailable: {error}")
    return cfg, checkpoint


def _require_native_config(
    params: GenerationParams, paths: Paths, subject: str = "H3 generation"
) -> None:
    if params.source is not None and params.source.repo is not None:
        return  # Checked against the published native config by the generation child.
    native = (
        upload_folder(paths, params.source.upload) / "comparison-recipe.json"
        if params.source is not None and params.source.upload is not None
        else paths.run_dir(params.source_run_id) / "native-config.json"
    )
    if native.is_symlink() or not native.is_file():
        _invalid(params, f"{subject} needs the saved effective native model/network recipe")


def _require_saved_recipe(params: GenerationParams, paths: Paths) -> None:
    _require_native_config(params, paths, "Generation")


def _capture_native_config(source_run: Path, run_dir: Path) -> None:
    shutil.copyfile(source_run / "native-config.json", run_dir / "source-native-config.json")


@dataclass(frozen=True)
class _GeneratorHook:
    """What the agent does for a row's ``generator`` hook besides the generic frame rules."""

    precondition: Callable[[GenerationParams, Paths], None] | None = None  # at validation
    capture: Callable[[Path, Path], None] | None = None  # at prepare: (source run, generation run)


# Registered names; ``model_table.HOOKS["generator"]`` lists the same ones.
_GENERATOR_HOOKS: dict[str, _GeneratorHook] = {
    "aitoolkit_image": _GeneratorHook(),
    "aitoolkit_arch_image": _GeneratorHook(
        precondition=_require_saved_recipe, capture=_capture_native_config
    ),
    "ltx_one_stage": _GeneratorHook(),
    "minimax_h3": _GeneratorHook(
        precondition=_require_native_config, capture=_capture_native_config
    ),
    "musubi_krea2_image": _GeneratorHook(),
}

# native_recipe hook name -> loader of the rules that read its recipe and initial weights.
_NATIVE_RECIPE_RULES: dict[str, Callable[[Paths], dict[str, Any]]] = {"minimax_h3": _h3_rules}


def _validate_generation(name: str, params: GenerationParams, paths: Paths) -> None:
    if paths.run_dir(params.run_id).exists():
        _invalid(params, "Choose a new generation run_id; existing outputs are kept")
    cfg, _ = _generation_source(params, paths)
    table = _model_table(paths)
    trainer = name.removeprefix("generate-")
    row = table["exact_row"](cfg.get("base_model"), trainer)
    generator = _row_hook(table, row, "generator")
    if row is None or generator is None or not params.checkpoint.endswith(".safetensors"):
        supported = table["trainer_default_row"](trainer)["model_ref"]
        _invalid(params, f"This generation path supports {supported} checkpoints only")
    short, video = row["short_name"], row["video"]
    frames = params.num_frames
    if video is None:
        if frames != 1:
            _invalid(params, f"{short} generation produces images; num_frames must be 1")
    else:
        if not table["frame_count_ok"](row, frames):
            law = video["frame_law"]
            shape = f"{law['step']}n+{law['first']}"
            if row["preview"]["still"]:
                _invalid(params, f"{short} generation needs 1 still frame or {shape} video frames")
            _invalid(params, f"{short} generation needs {shape} frames")
        if video["fixed_fps"] is not None and params.frame_rate != video["fixed_fps"]:
            _invalid(params, f"{short} generation uses exactly {video['fixed_fps']} fps")
    if params.style_references is not None:
        try:
            folder = upload_folder(paths, params.style_references.upload)
            stage_bytes(folder)
            for files in params.style_references.groups.values():
                for file in files:
                    image = folder / file
                    if not image.is_file() or image.is_symlink() or image.stat().st_size == 0:
                        raise ValueError(
                            "Upload every frozen style reference before generating its report"
                        )
        except (OSError, ValueError, AgentError) as error:
            _invalid(params, str(error), ("style_references",))
    precondition = _GENERATOR_HOOKS[generator].precondition
    if precondition is not None:
        precondition(params, paths)


# --- the spec and its builders ---------------------------------------------------------------


@dataclass(frozen=True)
class ServiceSpec:
    name: str
    params_model: type[ServiceParams]
    gpus: tuple[int, int]  # (min, max); max == ANY means unbounded
    port: int | None
    argv: Callable[[ServiceParams, list[int], Paths], list[str]]
    cwd: Callable[[ServiceParams, Paths], Path]
    # None asks for a path that does not depend on the params; a builder that needs them raises
    # TypeError (Supervisor._static_log_path).
    log_path: Callable[[ServiceParams | None, Paths], Path]
    env: Callable[[ServiceParams, Settings], dict[str, str]]
    prepare: Callable[[ServiceParams, Paths], None]
    run_id: Callable[[ServiceParams], str | None]
    # Every service declares the runtime and entrypoints its image must carry.
    available: Callable[[Paths], bool]
    # Extra arguments when the pod sends traces to Logfire (telemetry.py); only vLLM exports its own.
    telemetry_args: Callable[[Telemetry], list[str]] = lambda _telemetry: []
    # The 409 message when ``available`` is false: what the person can do about it.
    missing: str = (
        "This cloud GPU's image does not include {name}. Rent one with the matching image."
    )

    def gpu_count_ok(self, count: int) -> bool:
        low, high = self.gpus
        return count >= low and (high == ANY or count <= high)


def fake_argv(name: str, params: ServiceParams) -> list[str]:
    """What the supervisor runs instead of the real argv in fake mode (POD-SPEC §3).

    A service whose port is fixed by the catalog (TensorBoard) gets it added to the payload, so
    the fake binds where the real one would.
    """
    payload = params.model_dump(mode="json", exclude=set(SECRET_FIELDS))
    port = CATALOG[name].port if name in CATALOG else None
    if port is not None and "port" not in payload:
        payload["port"] = port
    return [sys.executable, "-m", "podagent.fakeservice", name, json.dumps(payload)]


P = TypeVar("P", bound=ServiceParams)


def _as(params: ServiceParams, kind: type[P]) -> P:
    if not isinstance(params, kind):
        raise TypeError(f"expected {kind.__name__}, got {type(params).__name__}")
    return params


def _no_run_id(_: ServiceParams) -> str | None:
    return None


def _params_run_id(params: ServiceParams) -> str | None:
    run_id = getattr(params, "run_id", None)
    return run_id if isinstance(run_id, str) else None


def _noop_prepare(_: ServiceParams, __: Paths) -> None:
    return None


def _logs(name: str) -> Callable[[ServiceParams | None, Paths], Path]:
    return lambda _params, paths: paths.logs / f"{name}.log"


def _workspace(_: ServiceParams, paths: Paths) -> Path:
    return paths.workspace


def _run_dir(params: ServiceParams, paths: Paths) -> Path:
    run_id = _params_run_id(params)
    if run_id is None:
        raise TypeError(f"{type(params).__name__} carries no run_id")
    return paths.run_dir(run_id)


def _trainer_log(params: ServiceParams | None, paths: Paths) -> Path:
    if params is None:
        raise TypeError("a trainer log sits in its run directory")
    return _run_dir(params, paths) / "trainer.log"


def _no_env(_: ServiceParams, __: Settings) -> dict[str, str]:
    return {}


def _hf_env(params: ServiceParams, _: Settings) -> dict[str, str]:
    """``HF_TOKEN`` from the ``hf_token`` param; absent, the child inherits the agent's."""
    token = getattr(params, "hf_token", None)
    return {"HF_TOKEN": token} if token else {}


def _vllm_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, VllmParams)
    argv = [
        paths.venv_bin("vllm", "vllm"),
        "serve",
        p.model,
        "--host",
        "0.0.0.0",
        "--port",
        str(p.port),
        "--max-model-len",
        str(p.max_model_len),
        "--gpu-memory-utilization",
        str(p.gpu_memory_utilization),
        "--dtype",
        p.dtype,
        "--max-num-seqs",
        str(p.max_num_seqs),
        "--download-dir",
        str(paths.hf_cache),
    ]
    if p.served_model_name is not None:
        argv += ["--served-model-name", p.served_model_name]
    return argv + list(p.extra_args)


def _vllm_env(params: ServiceParams, settings: Settings) -> dict[str, str]:
    p = _as(params, VllmParams)
    env = {"VLLM_API_KEY": p.api_key or settings.token, **_hf_env(params, settings)}
    if settings.telemetry is not None:
        env |= settings.telemetry.child_env("vllm")
    return env


def _tensorboard_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, TensorboardParams)
    return [
        paths.venv_bin("agent", "tensorboard"),
        "--logdir",
        p.logdir if p.logdir is not None else str(paths.runs),
        "--host",
        "127.0.0.1",
        "--port",
        str(CATALOG["tensorboard"].port),
        "--reload_multifile",
        "true",
        "--reload_interval",
        "15",
        "--path_prefix",
        "/tensorboard",
    ]


def _trainer_argv(trainer: str) -> Callable[[ServiceParams, list[int], Paths], list[str]]:
    def build(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
        cfg = _as(params, RunConfig)
        return [
            paths.venv_bin(trainer, "python"),
            str(paths.scripts / f"launch_{trainer}.py"),
            "--config",
            str(paths.run_dir(cfg.run_id) / RUN_JSON),
        ]

    return build


def _trainer_env(params: ServiceParams, settings: Settings) -> dict[str, str]:
    return {"PYTHONUNBUFFERED": "1", **_hf_env(params, settings)}


def _prestart_cleanup(params: RunConfig | GenerationParams, paths: Paths) -> None:
    keep = {params.run_id}
    datasets: set[Path] = set()
    if isinstance(params, GenerationParams):
        keep.add(params.source_run_id)
    elif isinstance(params, RunConfig):
        relative = Path(params.dataset.path).resolve().relative_to(paths.datasets.resolve())
        if not relative.parts:
            return  # a custom dataset rooted at datasets/ uses every child
        datasets.add(paths.datasets / relative.parts[0])
        if isinstance(params.regularization, FolderRegularization):
            reg_relative = (
                Path(params.regularization.path).resolve().relative_to(paths.datasets.resolve())
            )
            datasets.add(paths.datasets / reg_relative.parts[0])
    cleanup_datasets(paths, keep_run_ids=keep, keep_datasets=datasets)


def _cleanup_prepare(_: ServiceParams, paths: Paths) -> None:
    report = cleanup_datasets(paths)
    paths.logs.mkdir(parents=True, exist_ok=True)
    (paths.logs / "dataset-cleanup.json").write_text(json.dumps(report) + "\n")


def _cleanup_argv(_: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    return [
        paths.venv_bin("agent", "python"),
        "-m",
        "podagent.storage",
        "--report",
        str(paths.logs / "dataset-cleanup.json"),
    ]


def _minimax_h3_trainer_config(
    cfg: RunConfig, paths: Paths, run_dir: Path, payload: dict[str, Any]
) -> None:
    """The agent's half of the ``minimax_h3`` trainer_config hook: H3's quality recipe, the
    private initializer capture and any imported recipe go into run.json's ``extra``, so the
    saved run is the effective one. The launcher's half builds the native config from it."""
    rules = _h3_rules(paths)
    imported: dict[str, Any] = {}
    if cfg.initialization is not None:
        if cfg.resume:
            imported = rules["read_initialization"](
                run_dir, cfg.initialization.model_dump(), cfg.rank
            )
        else:
            folder = claim_initialization(paths, cfg.initialization.name)
            try:
                imported = rules["read_initialization"](
                    folder, cfg.initialization.model_dump(), cfg.rank
                )
                run_dir.mkdir(parents=True, exist_ok=False)
                for filename in ("initial-lora.safetensors", "initial-recipe.json"):
                    shutil.copyfile(folder / filename, run_dir / filename)
                rules["read_initialization"](run_dir, cfg.initialization.model_dump(), cfg.rank)
            finally:
                release_stage(paths, cfg.initialization.name)
    helper = paths.scripts / "launch_aitoolkit.py"
    if not helper.is_file():
        helper = Path(__file__).resolve().parents[3] / "scripts/launch_aitoolkit.py"
    merge = runpy.run_path(str(helper))["deep_merge"]
    videos = any(
        p.suffix.lower() in {".mp4", ".mov", ".m4v"} for p in Path(cfg.dataset.path).rglob("*")
    )
    quality = merge(rules["quality_settings"](video=videos), imported)
    payload["extra"] = merge(quality, cfg.extra)
    payload["extra"]["network"].update(linear=cfg.rank, linear_alpha=cfg.alpha)


# Registered names; ``model_table.HOOKS["trainer_config"]`` lists the same ones.
_TRAINER_CONFIG_HOOKS: dict[str, Callable[[RunConfig, Paths, Path, dict[str, Any]], None]] = {
    "minimax_h3": _minimax_h3_trainer_config,
}


def _trainer_prepare(params: ServiceParams, paths: Paths, *, trainer: str) -> None:
    """Create ``<runs>/<id>/`` (with ``tensorboard/``) and write ``run.json``, secrets stripped."""
    cfg = _as(params, RunConfig)
    run_dir = paths.run_dir(cfg.run_id)
    payload = cfg.model_dump(mode="json", exclude=set(SECRET_FIELDS))
    # Absent means off, or the recipe's value: a plain run's run.json is unchanged.
    for key in ("regularization", "repa", "augmentation", *TRAINER_SETTINGS):
        if payload.get(key) is None:
            payload.pop(key, None)
    table = _model_table(paths)
    config_hook = _row_hook(table, _run_row(table, cfg.base_model, trainer), "trainer_config")
    if config_hook is not None:
        _TRAINER_CONFIG_HOOKS[config_hook](cfg, paths, run_dir, payload)
    _prestart_cleanup(cfg, paths)
    (run_dir / RUN_STATE_FILE).unlink(missing_ok=True)
    (run_dir / "tensorboard").mkdir(parents=True, exist_ok=True)
    tmp = run_dir / f"{RUN_JSON}.tmp"
    tmp.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    os.replace(tmp, run_dir / RUN_JSON)
    manifest = Path(cfg.dataset.path) / "manifest.json"
    if manifest.is_file():
        # Keep the actual resolved Hub revision beside the run, even if the dataset is repulled.
        (run_dir / "dataset-manifest.json").write_text(manifest.read_text(), encoding="utf-8")


def _generation_prepare(params: ServiceParams, paths: Paths, *, trainer: str) -> None:
    cfg = _as(params, GenerationParams)
    source, checkpoint = _generation_source(cfg, paths)
    _prestart_cleanup(cfg, paths)
    for key in SECRET_FIELDS:
        source.pop(key, None)
    run_dir = paths.run_dir(cfg.run_id)
    run_dir.mkdir(parents=True, exist_ok=False)
    # A simultaneous resume may replace an unnumbered final save on another GPU. Capture
    # both selected inputs before launching either inference variant, not after base sampling.
    (run_dir / "source-run.json").write_text(json.dumps(source, indent=2) + "\n", encoding="utf-8")
    table = _model_table(paths)
    generator = _row_hook(table, _run_row(table, source.get("base_model"), trainer), "generator")
    capture = _GENERATOR_HOOKS[generator].capture if generator is not None else None
    if capture is not None:
        if cfg.source is None:
            capture(paths.run_dir(cfg.source_run_id), run_dir)
        elif cfg.source.upload is not None:
            shutil.copyfile(
                upload_folder(paths, cfg.source.upload) / "comparison-recipe.json",
                run_dir / "source-native-config.json",
            )
    digest = hashlib.sha256()
    if checkpoint is not None:
        with (
            checkpoint.open("rb") as src,
            (run_dir / "selected-checkpoint.safetensors").open("wb") as out,
        ):
            while chunk := src.read(1024 * 1024):
                out.write(chunk)
                digest.update(chunk)
    if cfg.style_references is not None:
        with STAGING_LOCK:
            folder = upload_folder(paths, cfg.style_references.upload)
            stage_bytes(folder)
            destination = run_dir / "style-references"
            destination.mkdir()
            for file in set(
                name for files in cfg.style_references.groups.values() for name in files
            ):
                image = folder / file
                if image.is_symlink() or not image.is_file():
                    raise ValueError("The frozen style reference upload changed")
                shutil.copyfile(image, destination / file)
    (run_dir / "generation.json").write_text(
        json.dumps(
            {
                **cfg.model_dump(mode="json", exclude=set(SECRET_FIELDS)),
                "checkpoint_sha256": digest.hexdigest() if checkpoint is not None else None,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )


def _draw_prepare(params: ServiceParams, paths: Paths) -> None:
    """Create the drawing's run directory and save its params for ``regularization.py``."""
    cfg = _as(params, DrawRegularizationParams)
    run_dir = paths.run_dir(cfg.run_id)
    run_dir.mkdir(parents=True, exist_ok=False)
    (run_dir / "regularization-draw.json").write_text(
        json.dumps(
            cfg.model_dump(mode="json", exclude=set(SECRET_FIELDS)), indent=2, ensure_ascii=False
        )
        + "\n",
        encoding="utf-8",
    )


def _draw_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, DrawRegularizationParams)
    return [
        paths.venv_bin("aitoolkit", "python"),
        str(paths.scripts / "regularization.py"),
        "draw",
        "--run",
        str(paths.run_dir(p.run_id)),
    ]


def _upscale_prepare(params: ServiceParams, paths: Paths) -> None:
    """Move the staged media into the run as its inputs and save the params for the script."""
    cfg = _as(params, UpscaleMediaParams)
    run_dir = paths.run_dir(cfg.run_id)
    with STAGING_LOCK:
        folder = upload_folder(paths, cfg.upload)
        stage_bytes(folder)
        run_dir.mkdir(parents=True, exist_ok=False)
        folder.rename(run_dir / "inputs")
    (run_dir / "upscale.json").write_text(
        json.dumps(cfg.model_dump(mode="json", exclude=set(SECRET_FIELDS)), indent=2) + "\n",
        encoding="utf-8",
    )


def _upscale_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, UpscaleMediaParams)
    return [
        paths.venv_bin("seedvr2", "python"),
        str(paths.scripts / "upscale_media.py"),
        "--run",
        str(paths.run_dir(p.run_id)),
    ]


def _reference_asset_prepare(params: ServiceParams, paths: Paths) -> None:
    """Move the staged media and manifest into the run as inputs and save reference-asset.json."""
    cfg = _as(params, ReferenceAssetParams)
    run_dir = paths.run_dir(cfg.run_id)
    with STAGING_LOCK:
        folder = upload_folder(paths, cfg.upload)
        stage_bytes(folder)
        manifest_path = folder / "manifest.json"
        if manifest_path.is_symlink() or not manifest_path.is_file():
            raise InvalidParams("Upload manifest.json before building reference assets")
        try:
            raw = json.loads(manifest_path.read_text(encoding="utf-8"))
            _reference_asset_rules(paths)["validate_manifest"](raw, input_dir=folder)
        except (OSError, json.JSONDecodeError, ValueError) as error:
            raise InvalidParams(str(error)) from None
        run_dir.mkdir(parents=True, exist_ok=False)
        folder.rename(run_dir / "inputs")
    (run_dir / "reference-asset.json").write_text(
        json.dumps(cfg.model_dump(mode="json", exclude=set(SECRET_FIELDS)), indent=2) + "\n",
        encoding="utf-8",
    )


def _reference_asset_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, ReferenceAssetParams)
    return [
        paths.venv_bin("aitoolkit", "python"),
        str(paths.scripts / "build_reference_asset.py"),
        "--run",
        str(paths.run_dir(p.run_id)),
    ]


def _generation_argv(trainer: str) -> Callable[[ServiceParams, list[int], Paths], list[str]]:
    def build(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
        p = _as(params, GenerationParams)
        return [
            paths.venv_bin(trainer, "python"),
            str(paths.scripts / "generate_results.py"),
            "--trainer",
            trainer,
            "--config",
            str(paths.run_dir(p.run_id) / "generation.json"),
        ]

    return build


def _pull_dataset_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, PullDatasetParams)
    if p.name is None:  # the model validator fills it in; guard the type all the same
        raise TypeError("PullDatasetParams.name is unset")
    if p.local_name is not None:
        source = ["--local-dir", str(paths.uploads / p.local_name)]
    elif p.repo_id is not None:
        source = ["--repo", p.repo_id]
    else:  # the model validator requires one of them; guard the type all the same
        raise TypeError("PullDatasetParams has neither repo_id nor local_name")
    argv = [
        paths.venv_bin("agent", "python"),
        str(paths.scripts / "pull_dataset.py"),
        *source,
        "--to",
        str(paths.datasets / p.name),
        "--split",
        p.split,
        "--image-column",
        p.image_column,
        "--caption-column",
        p.caption_column,
    ]
    if p.revision is not None:
        argv += ["--revision", p.revision]
    if p.id_column is not None:
        argv += ["--id-column", p.id_column]
    if p.only_metadata:
        argv.append("--only-metadata")
    return argv


def _pull_dataset_prepare(params: ServiceParams, paths: Paths) -> None:
    p = _as(params, PullDatasetParams)
    if p.local_name is not None:
        claim_stage(paths, p.local_name)


def _push_lora_argv(params: ServiceParams, _gpus: list[int], paths: Paths) -> list[str]:
    p = _as(params, PushLoraParams)
    argv = [
        paths.venv_bin("agent", "python"),
        str(paths.scripts / "push_lora.py"),
        "--run-dir",
        str(paths.run_dir(p.run_id)),
        "--repo",
        p.repo_id,
    ]
    if p.private:
        argv.append("--private")
    if not p.include_samples:
        argv.append("--no-samples")
    if p.all_checkpoints:
        argv.append("--all-checkpoints")
    if p.commit_message is not None:
        argv += ["--commit-message", p.commit_message]
    return argv


CATALOG: dict[str, ServiceSpec] = {
    "vllm": ServiceSpec(
        name="vllm",
        params_model=VllmParams,
        gpus=(1, 1),
        port=8000,
        argv=_vllm_argv,
        cwd=_workspace,
        log_path=_logs("vllm"),
        env=_vllm_env,
        prepare=_noop_prepare,
        run_id=_no_run_id,
        available=lambda paths: availability.command(paths, "vllm", "vllm"),
        telemetry_args=lambda telemetry: [VLLM_TRACES_FLAG, telemetry.traces_endpoint],
        missing="This computer's image has no {name}. Rent the computer with captioning "
        "(the image tag ending in -captioning) to caption on its GPU.",
    ),
    "tensorboard": ServiceSpec(
        name="tensorboard",
        params_model=TensorboardParams,
        gpus=(0, 0),
        port=6006,
        argv=_tensorboard_argv,
        cwd=_workspace,
        log_path=_logs("tensorboard"),
        env=_no_env,
        prepare=_noop_prepare,
        run_id=_no_run_id,
        available=lambda paths: availability.command(paths, "agent", "tensorboard"),
    ),
    "trainer-aitoolkit": ServiceSpec(
        name="trainer-aitoolkit",
        params_model=RunConfig,
        gpus=(1, ANY),
        port=None,
        argv=_trainer_argv("aitoolkit"),
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=lambda params, paths: _trainer_prepare(params, paths, trainer="aitoolkit"),
        run_id=_params_run_id,
        available=lambda paths: availability.trainer(paths, "aitoolkit"),
    ),
    "trainer-ltx": ServiceSpec(
        name="trainer-ltx",
        params_model=LtxRunConfig,
        gpus=(1, ANY),
        port=None,
        argv=_trainer_argv("ltx"),
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=lambda params, paths: _trainer_prepare(params, paths, trainer="ltx"),
        run_id=_params_run_id,
        available=lambda paths: availability.trainer(paths, "ltx"),
    ),
    "trainer-musubi": ServiceSpec(
        name="trainer-musubi",
        params_model=MusubiRunConfig,
        # Any GPUs the plan gives it, like the other trainers; one accelerate process uses the first.
        gpus=(1, ANY),
        port=None,
        argv=_trainer_argv("musubi"),
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=lambda params, paths: _trainer_prepare(params, paths, trainer="musubi"),
        run_id=_params_run_id,
        available=lambda paths: availability.trainer(paths, "musubi"),
    ),
    "cleanup-datasets": ServiceSpec(
        name="cleanup-datasets",
        params_model=ServiceParams,
        gpus=(0, 0),
        port=None,
        argv=_cleanup_argv,
        cwd=_workspace,
        log_path=_logs("cleanup-datasets"),
        env=_no_env,
        prepare=_cleanup_prepare,
        run_id=_no_run_id,
        available=lambda paths: availability.executable(paths.venv_bin("agent", "python")),
    ),
    "pull-dataset": ServiceSpec(
        name="pull-dataset",
        params_model=PullDatasetParams,
        gpus=(0, 0),
        port=None,
        argv=_pull_dataset_argv,
        cwd=_workspace,
        log_path=_logs("pull-dataset"),
        env=_hf_env,
        prepare=_pull_dataset_prepare,
        run_id=_no_run_id,
        available=lambda paths: availability.script(paths, "agent", "pull_dataset.py"),
    ),
    "draw-regularization": ServiceSpec(
        name="draw-regularization",
        params_model=DrawRegularizationParams,
        gpus=(1, 1),
        port=None,
        argv=_draw_argv,
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=_draw_prepare,
        run_id=_params_run_id,
        available=availability.regularization,
    ),
    "upscale-media": ServiceSpec(
        name="upscale-media",
        params_model=UpscaleMediaParams,
        gpus=(1, 1),
        port=None,
        argv=_upscale_argv,
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=_upscale_prepare,
        run_id=_params_run_id,
        available=availability.upscale,
        missing="This image has no SeedVR2 GPU runtime. Rent a GPU with a current trainer image to upscale.",
    ),
    "build-reference-asset": ServiceSpec(
        name="build-reference-asset",
        params_model=ReferenceAssetParams,
        gpus=(1, 1),
        port=None,
        argv=_reference_asset_argv,
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=_reference_asset_prepare,
        run_id=_params_run_id,
        available=availability.reference_asset,
        missing="This image has no MiniMax H3 VAE runtime. Rent a GPU with the AI Toolkit image to build reference assets.",
    ),
    "push-lora": ServiceSpec(
        name="push-lora",
        params_model=PushLoraParams,
        gpus=(0, 0),
        port=None,
        argv=_push_lora_argv,
        cwd=_workspace,
        log_path=_logs("push-lora"),
        env=_hf_env,
        prepare=_noop_prepare,
        run_id=_params_run_id,
        available=lambda paths: availability.script(paths, "agent", "push_lora.py"),
    ),
}

for _trainer in ("aitoolkit", "ltx", "musubi"):
    _name = f"generate-{_trainer}"
    CATALOG[_name] = ServiceSpec(
        name=_name,
        params_model=GenerationParams,
        gpus=(1, 1),
        port=None,
        argv=_generation_argv(_trainer),
        cwd=_run_dir,
        log_path=_trainer_log,
        env=_trainer_env,
        prepare=lambda params, paths, trainer=_trainer: _generation_prepare(
            params, paths, trainer=trainer
        ),
        run_id=_params_run_id,
        available=lambda paths, trainer=_trainer: availability.generation(paths, trainer),
    )

SERVICE_NAMES: tuple[str, ...] = tuple(CATALOG)
