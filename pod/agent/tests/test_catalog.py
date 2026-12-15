"""Catalog unit tests: param validation, argv/env/prepare builders, redaction (POD-SPEC §3, §4.1).

Pure: no subprocess, no network. Fixture triggers are NORA7 / IVAN9.
"""

from __future__ import annotations

import json
from dataclasses import replace
from pathlib import Path
from typing import Any

import pytest
from pydantic import ValidationError

from podagent.catalog import (
    CATALOG,
    SERVICE_NAMES,
    TRAINER_SETTINGS,
    VLLM_EXTRA_FLAGS,
    DrawRegularizationParams,
    LtxRunConfig,
    MusubiRunConfig,
    PullDatasetParams,
    PushLoraParams,
    RunConfig,
    TensorboardParams,
    VllmParams,
    parse_params,
    validate,
)
from podagent.settings import Paths, Settings
from podagent.supervisor import child_env
from podagent.telemetry import Telemetry

HF_SECRET = "hf_secret_token_value_000"


@pytest.fixture
def paths(tmp_path: Path) -> Paths:
    return Paths(workspace=tmp_path / "workspace", prefix=tmp_path / "opt")


def run_config(paths: Paths, **overrides: Any) -> dict[str, Any]:
    body: dict[str, Any] = {
        "run_id": "nora7-h3-001",
        "dataset": {"path": str(paths.datasets / "faces")},
        "triggers": ["NORA7"],
        "base_model": "black-forest-labs/FLUX.1-dev",
    }
    body.update(overrides)
    return body


def errors_of(exc: pytest.ExceptionInfo[ValidationError]) -> list[tuple[Any, ...]]:
    return [tuple(err["loc"]) for err in exc.value.errors()]


def test_vllm_argv_with_options(paths: Paths) -> None:
    params = VllmParams(
        model="Qwen/Qwen3-VL-32B-Instruct",
        port=8001,
        max_model_len=8192,
        gpu_memory_utilization=0.85,
        dtype="bfloat16",
        max_num_seqs=4,
        served_model_name="qwen3-vl",
        extra_args=["--enable-prefix-caching", "--limit-mm-per-prompt=image=4"],
    )
    argv = CATALOG["vllm"].argv(params, [0], paths)
    assert argv[argv.index("--port") + 1] == "8001"
    assert argv[argv.index("--max-model-len") + 1] == "8192"
    assert argv[argv.index("--gpu-memory-utilization") + 1] == "0.85"
    assert argv[argv.index("--dtype") + 1] == "bfloat16"
    assert argv[argv.index("--max-num-seqs") + 1] == "4"
    assert argv[argv.index("--served-model-name") + 1] == "qwen3-vl"
    assert argv[-2:] == ["--enable-prefix-caching", "--limit-mm-per-prompt=image=4"]


def test_vllm_secret_never_in_argv_and_redacted(paths: Paths) -> None:
    params = VllmParams(model="org/model", api_key="custom-key-1234")
    argv = CATALOG["vllm"].argv(params, [0], paths)
    assert "custom-key-1234" not in " ".join(argv)
    public = params.public()
    assert public["api_key"] == "***"
    assert public["model"] == "org/model"
    assert VllmParams(model="org/model").public()["api_key"] is None


@pytest.mark.parametrize(
    "args",
    [
        ["--host=0.0.0.0"],
        ["--download-dir=/tmp"],
        ["--trust-remote-code"],
        ["--api-key=other"],
        ["--revision=../../etc"],
        ["--ignore-sigterm"],
        ["--fail"],
        ["--orphan"],
        ["--seed=1", "--seed=2"],
        ["--max-num-batched-tokens=-1"],
    ],
)
def test_vllm_rejects_override_and_invalid_flags(args: list[str]) -> None:
    with pytest.raises(ValidationError):
        VllmParams(model="org/model", extra_args=args)


def test_vllm_allowlist_never_overlaps_the_fixed_argv(paths: Paths) -> None:
    """No allowlisted flag can repeat (and so override) a flag the builder already emits."""
    fixed = CATALOG["vllm"].argv(VllmParams(model="org/model", served_model_name="m"), [0], paths)
    emitted = {item for item in fixed if item.startswith("--")}
    assert emitted  # the builder emits --port, --download-dir, ... as separate elements
    assert emitted.isdisjoint(VLLM_EXTRA_FLAGS)
    for flag in ("--api-key", "--trust-remote-code", "--allowed-local-media-path", "--host"):
        assert flag not in VLLM_EXTRA_FLAGS


def test_vllm_local_model_must_live_under_models(paths: Paths) -> None:
    validate(VllmParams(model=str(paths.models / "local-vl")), paths)
    with pytest.raises(ValidationError) as exc:
        validate(VllmParams(model="/elsewhere/model"), paths)
    assert errors_of(exc) == [("model",)]
    assert exc.value.errors()[0]["type"] == "path_outside_workspace"
    with pytest.raises(ValidationError):
        validate(VllmParams(model=str(paths.models / ".." / "runs" / "x")), paths)
    with pytest.raises(ValidationError):  # the models dir itself is not a model
        validate(VllmParams(model=str(paths.models)), paths)


# --- tensorboard ---------------------------------------------------------------------------------


def test_tensorboard_is_only_reachable_through_the_agent(paths: Paths) -> None:
    argv = CATALOG["tensorboard"].argv(TensorboardParams(), [], paths)
    assert argv[argv.index("--host") + 1] == "127.0.0.1"
    assert argv[argv.index("--path_prefix") + 1] == "/tensorboard"


def test_tensorboard_custom_logdir(paths: Paths) -> None:
    logdir = str(paths.runs / "nora7-h3-001" / "tensorboard")
    params = TensorboardParams(logdir=logdir)
    validate(params, paths)
    argv = CATALOG["tensorboard"].argv(params, [], paths)
    assert argv[argv.index("--logdir") + 1] == logdir
    assert argv[argv.index("--port") + 1] == "6006"  # the catalog's port, never a param
    validate(TensorboardParams(logdir=str(paths.workspace)), paths)  # the workspace itself is ok


@pytest.mark.parametrize("logdir", ["/elsewhere", "/", "{ws}/../outside", "{ws}/runs/../.."])
def test_tensorboard_logdir_must_be_under_workspace(paths: Paths, logdir: str) -> None:
    params = TensorboardParams(logdir=logdir.format(ws=paths.workspace))
    with pytest.raises(ValidationError) as exc:
        validate(params, paths)
    assert errors_of(exc) == [("logdir",)]


@pytest.mark.parametrize(
    "bad", [{"logdir": "runs"}, {"logdir": ""}, {"port": 6006}, {"port": 7000}]
)
def test_tensorboard_rejects(bad: dict[str, Any]) -> None:
    with pytest.raises(ValidationError):
        TensorboardParams.model_validate(bad)


# --- trainers ------------------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("name", "trainer"),
    [("trainer-aitoolkit", "aitoolkit"), ("trainer-ltx", "ltx"), ("trainer-musubi", "musubi")],
)
def test_trainer_argv_cwd_log_run_id(paths: Paths, name: str, trainer: str) -> None:
    spec = CATALOG[name]
    cfg = RunConfig.model_validate(run_config(paths))
    run_dir = paths.workspace / "runs" / "nora7-h3-001"
    assert spec.argv(cfg, [1, 2], paths) == [
        str(paths.prefix / "venvs" / trainer / "bin" / "python"),
        str(paths.prefix / "pod" / "scripts" / f"launch_{trainer}.py"),
        "--config",
        str(run_dir / "run.json"),
    ]
    assert spec.cwd(cfg, paths) == run_dir
    assert spec.log_path(cfg, paths) == run_dir / "trainer.log"
    assert spec.run_id(cfg) == "nora7-h3-001"


def service_inputs(name: str, paths: Paths) -> dict[str, Any]:
    if name.startswith("trainer-"):
        return run_config(paths)
    if name.startswith("generate-"):
        return {
            "run_id": "generation",
            "source_run_id": "source",
            "checkpoint": "final.safetensors",
            "prompts": ["A person"],
            "seeds": [42],
        }
    if name == "draw-regularization":
        return draw_config(paths)
    return {
        "vllm": {"model": "org/model"},
        "comfy": {"run_id": "job"},
        "tensorboard": {},
        "cleanup-datasets": {},
        "pull-dataset": {"repo_id": "you/faces"},
        "push-lora": {"repo_id": "you/adapter", "run_id": "job"},
        "upscale-media": {"run_id": "upscale", "upload": "upscale"},
        "build-reference-asset": {"run_id": "asset", "upload": "asset"},
    }[name]


@pytest.mark.parametrize("name", SERVICE_NAMES)
def test_child_credentials_and_gpu_assignment(
    name: str, settings: Settings, monkeypatch: pytest.MonkeyPatch
) -> None:
    control = {
        "PODAGENT_TOKEN": settings.token,
        "RUNPOD_API_KEY": "account-key",
        "LOGFIRE_TOKEN": "pylf_v1_eu_fixture",
        "PODAGENT_CHECKPOINT_TOKEN_FILE": "/other/slot",
    }
    for key, value in control.items():
        monkeypatch.setenv(key, value)
    monkeypatch.setenv("VLLM_API_KEY", "test_stray_api_key")
    monkeypatch.setenv("HF_TOKEN", "expired")
    monkeypatch.setenv("HUGGING_FACE_HUB_TOKEN", "expired")
    monkeypatch.setenv("CUDA_DEVICE_ORDER", "FASTEST_FIRST")
    tracing = Telemetry(control["LOGFIRE_TOKEN"], {"runpod.pod_id": "fixture"})
    spec = CATALOG[name]
    body = service_inputs(name, settings.paths)
    if name not in {"cleanup-datasets", "tensorboard"}:
        body["hf_token"] = HF_SECRET
    params = spec.params_model.model_validate(body)
    gpus = [1, 2] if name.startswith("trainer-") else [0] if spec.gpus[0] else []
    env = child_env(spec, gpus, params, replace(settings, telemetry=tracing))
    assert control.keys().isdisjoint(env)
    assert "test_stray_api_key" not in env.values()
    assert env["CUDA_VISIBLE_DEVICES"] == ",".join(map(str, gpus))
    assert env["CUDA_DEVICE_ORDER"] == "PCI_BUS_ID"
    assert env["HF_HOME"] == str(settings.paths.hf_cache)
    assert env["MODELS_PATH"] == str(settings.paths.models / "ai-toolkit")
    if name == "tensorboard":
        assert {"HF_TOKEN", "HUGGING_FACE_HUB_TOKEN"}.isdisjoint(env)
    if "hf_token" in body:
        assert env["HF_TOKEN"] == HF_SECRET
        assert params.public()["hf_token"] == "***"
    argv = spec.argv(params, gpus, settings.paths) + spec.telemetry_args(tracing)
    assert argv and Path(argv[0]).is_absolute()
    for secret in (*control.values(), HF_SECRET, "test_stray_api_key"):
        assert secret not in " ".join(argv) and secret not in json.dumps(params.public())
    if name == "vllm":
        assert env["VLLM_API_KEY"] == settings.token
        assert env["OTEL_EXPORTER_OTLP_TRACES_HEADERS"] == f"Authorization={tracing.token}"
        assert env["OTEL_RESOURCE_ATTRIBUTES"] == "runpod.pod_id=fixture"
        assert argv[argv.index("--otlp-traces-endpoint") + 1] == tracing.traces_endpoint
        custom = params.model_copy(update={"api_key": "custom-secret"})
        assert child_env(spec, gpus, custom, settings)["VLLM_API_KEY"] == "custom-secret"
    else:
        assert "VLLM_API_KEY" not in env
        assert all(tracing.token not in value for value in env.values())


def draw_config(paths: Paths) -> dict[str, Any]:
    return {
        "run_id": "draw",
        "dataset": {"path": str(paths.datasets / "subjects")},
        "base_model": "black-forest-labs/FLUX.1-dev",
        "regularization": {
            "source": "generate",
            "images": 2,
            "weight": 1.0,
            "generation": {"steps": 28, "guidance_scale": 1.0, "seed": 0},
            "class_nouns": {"NORA7": "person"},
        },
    }


def test_draw_config_excludes_transient_hf_token(paths: Paths) -> None:
    params = DrawRegularizationParams.model_validate(draw_config(paths) | {"hf_token": HF_SECRET})
    CATALOG["draw-regularization"].prepare(params, paths)
    saved = (paths.run_dir("draw") / "regularization-draw.json").read_text()
    assert HF_SECRET not in saved and "hf_token" not in json.loads(saved)


@pytest.mark.parametrize("name", ["trainer-aitoolkit", "trainer-ltx"])
@pytest.mark.parametrize("train_audio", [True, False])
def test_trainer_prepare_writes_run_json_without_secrets(
    paths: Paths, name: str, train_audio: bool
) -> None:
    spec = CATALOG[name]
    cfg = RunConfig.model_validate(
        run_config(
            paths,
            hf_token=HF_SECRET,
            train_audio=train_audio,
            profile="h3-still",
            sample_prompts=["NORA7 woman, studio portrait, soft key light"],
            hub={"repo_id": "you/nora7-h3-lora"},
            extra={"train": {"optimizer": "prodigy"}},
        )
    )
    run_dir = paths.runs / "nora7-h3-001"
    assert not run_dir.exists()
    spec.prepare(cfg, paths)
    assert (run_dir / "tensorboard").is_dir()
    assert not (run_dir / "run.json.tmp").exists()
    written = json.loads((run_dir / "run.json").read_text(encoding="utf-8"))
    assert "hf_token" not in written
    assert HF_SECRET not in (run_dir / "run.json").read_text(encoding="utf-8")
    assert written["run_id"] == "nora7-h3-001"
    assert written["dataset"] == {"path": str(paths.datasets / "faces"), "caption_ext": "txt"}
    assert written["triggers"] == ["NORA7"]
    assert written["profile"] == "h3-still"
    assert written["train_audio"] is train_audio
    assert written["base_model"] == "black-forest-labs/FLUX.1-dev"
    assert written["hub"]["private"] is True and not written["hub"]["push_on_finish"]
    assert written["extra"] == {"train": {"optimizer": "prodigy"}}
    assert not set(TRAINER_SETTINGS) & set(written)

    # A second prepare (resume) overwrites run.json and leaves the directory alone.
    (run_dir / "output").mkdir()
    cfg2 = RunConfig.model_validate(run_config(paths, steps=3000))
    spec.prepare(cfg2, paths)
    assert json.loads((run_dir / "run.json").read_text())["steps"] == 3000
    assert (run_dir / "output").is_dir()


@pytest.mark.parametrize(
    ("service", "fields"),
    [
        ("trainer-aitoolkit", {"run_id": "../x"}),
        ("trainer-ltx", {"run_id": "a/b"}),
        ("trainer-musubi", {"run_id": "/abs"}),
        ("push-lora", {"run_id": "../x"}),
        ("pull-dataset", {"repo_id": "you/.."}),
        ("pull-dataset", {"name": "a/b"}),
        ("pull-dataset", {"name": "../x"}),
        ("vllm", {"model": "../x"}),
        ("trainer-aitoolkit", {"base_model": "../x"}),
    ],
)
def test_untrusted_names_cannot_escape_their_directory(
    paths: Paths, service: str, fields: dict[str, str]
) -> None:
    with pytest.raises(ValidationError):
        CATALOG[service].params_model.model_validate(service_inputs(service, paths) | fields)


def test_run_config_dataset_path_must_be_under_datasets(paths: Paths) -> None:
    validate(RunConfig.model_validate(run_config(paths)), paths)
    for bad in (
        "/elsewhere/faces",
        str(paths.runs / "faces"),
        str(paths.datasets),
        str(paths.datasets / ".." / "runs" / "faces"),
        str(paths.datasets / "faces" / ".." / ".." / "runs"),
    ):
        cfg = RunConfig.model_validate(run_config(paths, dataset={"path": bad}))
        with pytest.raises(ValidationError) as exc:
            validate(cfg, paths)
        assert errors_of(exc) == [("dataset", "path")], bad
        assert exc.value.errors()[0]["type"] == "path_outside_workspace"


def test_run_config_local_base_model_must_be_under_models(paths: Paths) -> None:
    validate(
        RunConfig.model_validate(run_config(paths, base_model=str(paths.models / "h3"))), paths
    )
    cfg = RunConfig.model_validate(run_config(paths, base_model="/elsewhere/h3"))
    with pytest.raises(ValidationError) as exc:
        validate(cfg, paths)
    assert errors_of(exc) == [("base_model",)]
    both = RunConfig.model_validate(
        run_config(paths, base_model="/elsewhere/h3", dataset={"path": "/elsewhere/faces"})
    )
    with pytest.raises(ValidationError) as exc:
        validate(both, paths)
    assert errors_of(exc) == [("dataset", "path"), ("base_model",)]


def test_run_config_extra_paths_must_be_under_workspace(paths: Paths) -> None:
    """``extra`` is deep-merged last by the wrappers; path-bearing keys in it are checked here
    too, so the API answers 422 before run.json is written."""
    fine = {
        "training_folder": str(paths.runs / "shared"),
        "log_dir": None,
        "train": {"optimizer": "prodigy"},
        "datasets": [{"folder_path": str(paths.datasets / "other"), "caption_ext": "txt"}],
        "model": {"name_or_path": "vendor/h3-base", "load_checkpoint": str(paths.models / "x")},
        "data": {"preprocessed_data_root": str(paths.runs / "shared" / "pre")},
        "output_dir": str(paths.workspace),  # the workspace itself is inside the workspace
        "config": {"process": [{"training_folder": str(paths.runs / "p")}]},
    }
    validate(RunConfig.model_validate(run_config(paths, extra=fine)), paths)
    cases: list[tuple[dict[str, Any], tuple[str | int, ...]]] = [
        ({"training_folder": "/opt/venvs/agent"}, ("extra", "training_folder")),
        ({"training_folder": "relative/output"}, ("extra", "training_folder")),
        ({"training_folder": 7}, ("extra", "training_folder")),
        ({"log_dir": "/var/log"}, ("extra", "log_dir")),
        ({"datasets": [{"folder_path": "/"}]}, ("extra", "datasets", 0, "folder_path")),
        ({"model": {"name_or_path": "/etc"}}, ("extra", "model", "name_or_path")),
        ({"model": {"name_or_path": "../../etc"}}, ("extra", "model", "name_or_path")),
        ({"model": {"name_or_path": None}}, ("extra", "model", "name_or_path")),
        ({"model": {"model_source": "/elsewhere"}}, ("extra", "model", "model_source")),
        ({"model": {"load_checkpoint": "/elsewhere.st"}}, ("extra", "model", "load_checkpoint")),
        ({"output_dir": str(paths.workspace.parent)}, ("extra", "output_dir")),
        ({"data": {"preprocessed_data_root": "/"}}, ("extra", "data", "preprocessed_data_root")),
        (
            {"config": {"process": [{"training_folder": "/"}]}},
            ("extra", "config", "process", 0, "training_folder"),
        ),
    ]
    for extra, loc in cases:
        cfg = RunConfig.model_validate(run_config(paths, extra=extra))
        with pytest.raises(ValidationError) as exc:
            validate(cfg, paths)
        assert errors_of(exc) == [loc], extra
    # the finding's request, through parse_params, lists both offending keys
    bad = {"training_folder": "/opt/venvs/agent", "datasets": [{"folder_path": "/"}]}
    with pytest.raises(ValidationError) as exc:
        parse_params("trainer-aitoolkit", run_config(paths, extra=bad), paths)
    assert errors_of(exc) == [
        ("extra", "training_folder"),
        ("extra", "datasets", 0, "folder_path"),
    ]


# --- pull-dataset --------------------------------------------------------------------------------


def test_pull_dataset_argv_with_options(paths: Paths) -> None:
    params = PullDatasetParams(
        repo_id="you/nora7-faces",
        name="faces-v2",
        split="validation",
        revision="abc123",
        image_column="img",
        caption_column="text",
        id_column="file_name",
        hf_token=HF_SECRET,
    )
    argv = CATALOG["pull-dataset"].argv(params, [], paths)
    assert argv[argv.index("--to") + 1] == str(paths.datasets / "faces-v2")
    assert argv[argv.index("--split") + 1] == "validation"
    assert argv[argv.index("--revision") + 1] == "abc123"
    assert argv[argv.index("--image-column") + 1] == "img"
    assert argv[argv.index("--caption-column") + 1] == "text"
    assert argv[argv.index("--id-column") + 1] == "file_name"
    assert HF_SECRET not in " ".join(argv)


def test_push_requires_explicit_publication(paths: Paths) -> None:
    params = PushLoraParams(run_id="nora7-h3-001", repo_id="you/nora7-h3-lora")
    build = CATALOG["push-lora"].argv
    assert "--private" in build(params, [], paths)
    assert "--private" not in build(params.model_copy(update={"private": False}), [], paths)


# --- LTX: the trainer-specific rule lives in its params model ---------------------------------


def test_ltx_preprocess_is_checked_by_the_ltx_params_model(paths: Paths) -> None:
    bad = run_config(paths, extra={"preprocess": {"args": ["--output-dir=/tmp"]}, "lora": {}})
    with pytest.raises(ValidationError) as exc:
        LtxRunConfig.model_validate(bad)
    assert [(e["type"], tuple(e["loc"])) for e in exc.value.errors()] == [
        ("preprocess_args", ("extra", "preprocess"))
    ]
    with pytest.raises(ValidationError):
        parse_params("trainer-ltx", bad, paths)
    # The rule is LTX's: ai-toolkit has no preprocess step and keeps a free-form extra.
    assert isinstance(parse_params("trainer-aitoolkit", bad, paths), RunConfig)
    good = {"resolution_buckets": "768x768x49", "args": ["--decode", "--batch-size=2"]}
    cfg = LtxRunConfig.model_validate(run_config(paths, extra={"preprocess": good, "lora": {}}))
    assert cfg.extra == {"preprocess": good, "lora": {}}
    assert LtxRunConfig.model_validate(run_config(paths)).extra == {}


# --- musubi-tuner: extra holds args only, the row is the recipe, and there is no Resume ----------


def musubi_config(paths: Paths, **overrides: Any) -> dict[str, Any]:
    return run_config(paths, base_model="krea/Krea-2-Raw", **overrides)


def test_musubi_extra_holds_only_unreserved_args(paths: Paths) -> None:
    good = {"args": {"optimizer_type": "AdamW8bit", "fp8_base": False, "blocks_to_swap": None}}
    assert MusubiRunConfig.model_validate(musubi_config(paths, extra=good)).extra == good
    assert MusubiRunConfig.model_validate(musubi_config(paths)).extra == {}
    for bad, reason in (
        ({"train": {}}, "holds only args"),
        ({"args": {"dit": "raw.safetensors"}}, "the wrapper sets this"),
        ({"args": {"output_dir": "x"}}, "the wrapper sets this"),
        ({"args": {"vae_dtype": "/workspace/elsewhere"}}, "name a path"),
        ({"args": {"Bad-Flag": 1}}, "not a musubi-tuner flag name"),
        ({"args": {"network_args": ["a"]}}, "must be a string, number"),
    ):
        with pytest.raises(ValidationError, match=reason) as exc:
            parse_params("trainer-musubi", musubi_config(paths, extra=bad), paths)
        assert [e["type"] for e in exc.value.errors()] == ["musubi_extra"]
    # The rule is musubi-tuner's: the AI Toolkit service keeps a free-form extra.
    assert isinstance(
        parse_params("trainer-aitoolkit", run_config(paths, extra={"train": {}}), paths), RunConfig
    )


def test_musubi_refuses_ai_toolkit_fields_and_resume(paths: Paths) -> None:
    with pytest.raises(ValidationError, match="caption_dropout: AI Toolkit settings"):
        parse_params("trainer-musubi", musubi_config(paths, caption_dropout=0.1), paths)
    with pytest.raises(ValidationError, match="not available on the musubi-tuner trainer"):
        parse_params(
            "trainer-musubi",
            musubi_config(
                paths,
                repa={
                    "encoder": "facebook/dinov2-giant",
                    "block_index": 8,
                    "weight": 0.5,
                    "projector": "mlp",
                    "projector_dim": 2048,
                    "encoder_resolution": 518,
                },
            ),
            paths,
        )
    with pytest.raises(ValidationError, match="cannot continue a run") as exc:
        parse_params("trainer-musubi", musubi_config(paths, resume=True), paths)
    assert errors_of(exc) == [("resume",)]


def test_trainer_settings_are_refused_where_they_cannot_apply(paths: Paths) -> None:
    body = run_config(paths, caption_dropout=0.1)
    assert parse_params("trainer-aitoolkit", body, paths).trainer_settings() == ["caption_dropout"]
    with pytest.raises(ValidationError, match="caption_dropout: AI Toolkit settings"):
        parse_params("trainer-ltx", body, paths)
    h3 = run_config(paths, base_model="Comfy-Org/MiniMax-H3", caption_dropout=0.1)
    with pytest.raises(ValidationError, match="caption_dropout: this model's own recipe"):
        parse_params("trainer-aitoolkit", h3, paths)
    # Warmup belongs to the warmup schedule: the run's own, else the model's.
    qwen = run_config(paths, base_model="Qwen/Qwen-Image-2.1", lr_warmup_steps=100)
    assert parse_params("trainer-aitoolkit", qwen, paths).lr_warmup_steps == 100
    with pytest.raises(ValidationError, match="lr_warmup_steps: needs lr_scheduler"):
        parse_params("trainer-aitoolkit", {**qwen, "lr_scheduler": "cosine"}, paths)
    with pytest.raises(ValidationError, match="lr_warmup_steps: needs lr_scheduler"):
        parse_params("trainer-aitoolkit", run_config(paths, lr_warmup_steps=100), paths)
