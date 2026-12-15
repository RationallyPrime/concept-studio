"""Real agent admission/capture of fixed H3 initializer slots; inference stays offline."""

import hashlib
import json
import runpy
import shutil
import struct
from pathlib import Path

import pytest
from pydantic import ValidationError

from podagent.catalog import CATALOG, parse_params
from podagent.errors import Validation
from podagent.uploads import claim_initialization, claim_stage, release_stage

RULES = runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts/h3_recipe.py"))


def initializer(paths):
    folder = paths.uploads / "init-fixture"
    folder.mkdir(parents=True)
    key = "diffusion_model.blocks.20.attn.out_proj"
    header = json.dumps(
        {
            key + ".lora_A.weight": {"dtype": "F32", "shape": [2, 4], "data_offsets": [0, 32]},
            key + ".lora_B.weight": {"dtype": "F32", "shape": [4, 2], "data_offsets": [32, 64]},
        }
    ).encode()
    (folder / "initial-lora.safetensors").write_bytes(
        struct.pack("<Q", len(header)) + header + bytes(64)
    )
    quality = RULES["quality_settings"]()
    recipe = {section: quality[section] for section in ("model", "network", "train", "dataset")}
    recipe["network"].update(linear=2, linear_alpha=2)
    recipe["network"]["network_kwargs"] = {"only_if_contains": ["blocks.20.attn.out_proj"]}
    (folder / "initial-recipe.json").write_text(json.dumps(recipe))
    return {
        "name": folder.name,
        "lora_sha256": hashlib.sha256(
            (folder / "initial-lora.safetensors").read_bytes()
        ).hexdigest(),
        "recipe_sha256": hashlib.sha256((folder / "initial-recipe.json").read_bytes()).hexdigest(),
    }


def request(paths, init):
    dataset = paths.datasets / "approved"
    dataset.mkdir(parents=True, exist_ok=True)
    (dataset / "photo.png").write_bytes(b"synthetic input")
    (dataset / "photo.txt").write_text("NORA7 beside IVAN9")
    return {
        "run_id": "fresh-h3",
        "dataset": {"path": str(dataset)},
        "base_model": "Comfy-Org/MiniMax-H3",
        "triggers": ["NORA7", "IVAN9"],
        "rank": 2,
        "alpha": 4,
        "steps": 3,
        "initialization": init,
    }


def test_upload_only_exact_weight_slot_and_auth_before_body(client, anon_client, settings):
    assert (
        anon_client.put("/uploads/init-test/initial-lora.safetensors", content=b"bytes").status_code
        == 401
    )
    assert (
        client.put("/uploads/init-test/initial-lora.safetensors", content=b"bytes").status_code
        == 200
    )
    assert (
        client.put("/uploads/init-test/arbitrary.safetensors", content=b"bytes").status_code == 422
    )
    assert not (settings.paths.uploads / "init-test/arbitrary.safetensors").exists()


def test_claim_fixed_pair_blocks_writes_and_cannot_install_as_dataset(settings, client):
    init = initializer(settings.paths)
    claim_initialization(settings.paths, init["name"])
    try:
        assert (
            client.put(f"/uploads/{init['name']}/initial-recipe.json", content=b"new").status_code
            == 422
        )
    finally:
        release_stage(settings.paths, init["name"])
    (settings.paths.uploads / init["name"] / "metadata.jsonl").write_text("{}\n")
    with pytest.raises(Validation, match="separate stage"):
        claim_stage(settings.paths, init["name"])
    with pytest.raises(Validation, match="exactly"):
        claim_initialization(settings.paths, init["name"])


@pytest.mark.parametrize(
    "change",
    [
        {"rank": 4},
        {"base_model": "black-forest-labs/FLUX.1-dev"},
        {
            "initialization": {
                "name": "../outside",
                "lora_sha256": "a" * 64,
                "recipe_sha256": "b" * 64,
            }
        },
    ],
)
def test_initializer_rejected_before_run_created(settings, change):
    init = initializer(settings.paths)
    with pytest.raises(ValidationError):
        parse_params(
            "trainer-aitoolkit", {**request(settings.paths, init), **change}, settings.paths
        )
    assert not settings.paths.run_dir("fresh-h3").exists()


def test_new_run_captures_private_weights_and_recipe_and_preserves_effective_settings(settings):
    paths = settings.paths
    init = initializer(paths)
    raw = request(paths, init)
    params = parse_params("trainer-aitoolkit", raw, paths)
    CATALOG["trainer-aitoolkit"].prepare(params, paths)
    run = paths.run_dir(raw["run_id"])
    payload = json.loads((run / "run.json").read_text())
    assert payload["extra"]["network"]["linear"] == 2
    assert payload["extra"]["network"]["linear_alpha"] == 4
    assert payload["extra"]["network"]["network_kwargs"]["only_if_contains"] == [
        "blocks.20.attn.out_proj"
    ]
    original = (run / "initial-lora.safetensors").read_bytes()
    (paths.uploads / init["name"] / "initial-lora.safetensors").write_bytes(b"later replacement")
    assert (run / "initial-lora.safetensors").read_bytes() == original
    assert not (paths.uploads / init["name"] / ".installing").exists()
    assert not (run / "output").exists()
    with pytest.raises(ValidationError, match="NEW"):
        parse_params("trainer-aitoolkit", raw, paths)


def test_changed_sha_or_old_native_job_refused(settings):
    init = initializer(settings.paths)
    raw = request(settings.paths, init)
    init["lora_sha256"] = "0" * 64
    with pytest.raises(ValidationError, match="checksum"):
        parse_params("trainer-aitoolkit", raw, settings.paths)


def test_h3_generation_captures_native_recipe_and_allows_still_or_video(settings):
    paths = settings.paths
    run = paths.run_dir("source")
    (run / "output").mkdir(parents=True)
    (run / "output/chosen.safetensors").write_bytes(b"synthetic weights")
    (run / "run.json").write_text(json.dumps({"base_model": RULES["MODEL"]}))
    native = {"config": {"process": [{"model": {"arch": "minimax_h3"}, "network": {"linear": 32}}]}}
    (run / "native-config.json").write_text(json.dumps(native))
    raw = {
        "run_id": "comparison",
        "source_run_id": "source",
        "checkpoint": "chosen.safetensors",
        "prompts": ["NORA7 and IVAN9 walk"],
        "seeds": [42],
        "num_frames": 39,
        "frame_rate": 24,
    }
    for count in (1, 5, 22, 39, 243):
        parse_params("generate-aitoolkit", {**raw, "num_frames": count}, paths)
    for change in ({"num_frames": 17}, {"num_frames": 4}, {"frame_rate": 30}):
        with pytest.raises(ValidationError):
            parse_params("generate-aitoolkit", {**raw, **change}, paths)
    params = parse_params("generate-aitoolkit", raw, paths)
    CATALOG["generate-aitoolkit"].prepare(params, paths)
    target = paths.run_dir("comparison")
    (run / "native-config.json").write_text("replacement")
    assert json.loads((target / "source-native-config.json").read_text()) == native


def test_initialized_resume_uses_captured_pair_after_stage_deleted(settings, monkeypatch):
    paths = settings.paths
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(paths.workspace))
    init = initializer(paths)
    raw = request(paths, init)
    CATALOG["trainer-aitoolkit"].prepare(parse_params("trainer-aitoolkit", raw, paths), paths)
    run = paths.run_dir(raw["run_id"])
    shutil.rmtree(paths.uploads / init["name"])
    checkpoint = run / f"output/{raw['run_id']}/{raw['run_id']}_000002.safetensors"
    checkpoint.parent.mkdir(parents=True)
    header = json.dumps({"__metadata__": {"training_info": json.dumps({"step": 2})}}).encode()
    checkpoint.write_bytes(struct.pack("<Q", len(header)) + header)
    saved = json.loads((run / "run.json").read_text())
    resumed = {**saved, "resume": True, "steps": 4}
    params = parse_params("trainer-aitoolkit", resumed, paths)
    CATALOG["trainer-aitoolkit"].prepare(params, paths)
    wrapper = runpy.run_path(
        str(Path(__file__).resolve().parents[2] / "scripts/launch_aitoolkit.py")
    )
    native = wrapper["build_native_config"](
        wrapper["validate_run_config"](resumed, paths.workspace), run
    )
    process = native["config"]["process"][0]
    assert process["network"]["pretrained_lora_path"] == str(run / "initial-lora.safetensors")
    assert "start_step" not in process["train"]
    assert process["train"]["steps"] == 4
    assert (run / "initial-recipe.json").exists() and checkpoint.exists()
    with pytest.raises(ValidationError, match="initialization"):
        parse_params("trainer-aitoolkit", {**resumed, "initialization": None}, paths)


@pytest.mark.parametrize("paired", [False, True])
def test_published_h3_recipe_matches_actual_trainer_partition(settings, monkeypatch, paired):
    paths = settings.paths
    raw = request(paths, None)
    dataset = Path(raw["dataset"]["path"])
    if paired:
        pair = {"target": "photo.png", "character": "person.png", "outfit": "suit.png"}
        (dataset / "person.png").write_bytes(b"person")
        (dataset / "suit.png").write_bytes(b"suit")
        (dataset / "pairs.json").write_text(
            json.dumps({"version": 1, "roles": ["character", "outfit"], "pairs": [pair]})
        )

    params = parse_params("trainer-aitoolkit", raw, paths)
    CATALOG["trainer-aitoolkit"].prepare(params, paths)
    run = paths.run_dir(raw["run_id"])
    payload = json.loads((run / "run.json").read_text())
    helper = runpy.run_path(
        str(Path(__file__).resolve().parents[2] / "scripts/launch_aitoolkit.py")
    )
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(dataset.parent.parent))
    cfg = helper["validate_run_config"](payload, dataset.parent.parent)
    native = helper["build_native_config"](cfg, run)["config"]["process"][0]["model"]
    saved = payload["extra"]["model"]
    partition = "ref2va_pruned" if paired else "fl2va_pruned"
    assert saved["model_kwargs"]["partition"] == native["model_kwargs"]["partition"] == partition
    assert saved["arch"] == native["arch"]
    assert saved["use_training_adapter"] == ("assistant_lora_path" in native) == (not paired)


def test_malformed_pairing_is_a_validation_error_before_publishing_run(settings):
    paths = settings.paths
    raw = request(paths, None)
    (Path(raw["dataset"]["path"]) / "pairs.json").write_text("{}")
    params = parse_params("trainer-aitoolkit", raw, paths)
    with pytest.raises(Validation, match=r"pairs\.json"):
        CATALOG["trainer-aitoolkit"].prepare(params, paths)
    assert not (paths.run_dir(raw["run_id"]) / "run.json").exists()


@pytest.mark.parametrize(
    ("sampling", "skips_first"),
    [
        ({}, True),
        ({"sample_every": 1, "sample_prompts": ["NORA7"]}, False),
        ({"sample_every": 1, "sample_prompts": []}, True),
        # Only the request's own setting keeps a sampled run from drawing the untrained model.
        (
            {
                "sample_every": 1,
                "sample_prompts": ["NORA7"],
                "extra": {"train": {"skip_first_sample": True}},
            },
            True,
        ),
    ],
)
def test_a_sampled_run_draws_the_untrained_model_through_the_agent(
    settings, monkeypatch, sampling, skips_first
):
    paths = settings.paths
    raw = {**request(paths, initializer(paths)), "sample_every": 0, **sampling}
    params = parse_params("trainer-aitoolkit", raw, paths)
    CATALOG["trainer-aitoolkit"].prepare(params, paths)
    run = paths.run_dir(raw["run_id"])
    payload = json.loads((run / "run.json").read_text())
    assert payload["extra"]["train"]["skip_first_sample"] is skips_first
    # The launcher reads that receipt: the native recipe draws the same first picture.
    launcher = runpy.run_path(str(Path(__file__).parents[2] / "scripts/launch_aitoolkit.py"))
    monkeypatch.setenv("PODAGENT_WORKSPACE", str(paths.workspace))
    cfg = launcher["validate_run_config"](payload, paths.workspace)
    native = launcher["build_native_config"](cfg, run)["config"]["process"][0]
    assert native["train"]["skip_first_sample"] is skips_first


@pytest.mark.parametrize("paired", [False, True])
@pytest.mark.parametrize("installed_scripts", [True, False])
def test_catalog_h3_prepare_reads_deep_merge_from_launch_common(
    settings, monkeypatch, paired, installed_scripts
):
    """catalog.py looks up deep_merge in launch_common.py and sibling h3_dataset.py, not launch_aitoolkit.py."""
    import podagent.catalog as catalog_module

    paths = settings.paths
    root = Path(__file__).resolve().parents[3]
    if installed_scripts:
        paths.scripts.mkdir(parents=True, exist_ok=True)
        for name in ("launch_common.py", "h3_dataset.py"):
            shutil.copy2(root / "pod/scripts" / name, paths.scripts / name)
        assert not (paths.scripts / "launch_aitoolkit.py").exists()

    loaded: list[Path] = []
    real_run_path = catalog_module.runpy.run_path

    def record_run_path(path, *args, **kwargs):
        loaded.append(Path(path).resolve())
        return real_run_path(path, *args, **kwargs)

    monkeypatch.setattr(catalog_module.runpy, "run_path", record_run_path)

    raw = request(paths, None)
    dataset = Path(raw["dataset"]["path"])
    if paired:
        pair = {"target": "photo.png", "character": "person.png", "outfit": "suit.png"}
        (dataset / "person.png").write_bytes(b"person")
        (dataset / "suit.png").write_bytes(b"suit")
        (dataset / "pairs.json").write_text(
            json.dumps({"version": 1, "roles": ["character", "outfit"], "pairs": [pair]})
        )
    params = parse_params("trainer-aitoolkit", raw, paths)
    CATALOG["trainer-aitoolkit"].prepare(params, paths)
    payload = json.loads((paths.run_dir(raw["run_id"]) / "run.json").read_text())
    expected_partition = "ref2va_pruned" if paired else "fl2va_pruned"
    assert payload["extra"]["model"]["model_kwargs"]["partition"] == expected_partition
    assert payload["extra"]["network"]["linear"] == 2
    assert payload["extra"]["network"]["linear_alpha"] == 4
    expected_dir = (
        paths.scripts.resolve() if installed_scripts else (root / "pod/scripts").resolve()
    )
    assert (expected_dir / "launch_common.py") in loaded
    assert (expected_dir / "h3_dataset.py") in loaded
    assert all(p.name != "launch_aitoolkit.py" for p in loaded)
